defmodule MatterEx.MessageHandlerTest do
  use ExUnit.Case

  alias MatterEx.IM
  alias MatterEx.MessageHandler
  alias MatterEx.{PASE, SecureChannel}
  alias MatterEx.Protocol.{MessageCodec, ProtocolID}
  alias MatterEx.Protocol.MessageCodec.{Header, ProtoHeader}
  alias MatterEx.TestFabric

  @passcode 20_202_021
  @salt :crypto.strong_rand_bytes(32)
  @iterations 1000

  # Test device for IM routing
  defmodule TestLight do
    use MatterEx.Device,
      vendor_name: "TestCo",
      product_name: "TestLight",
      vendor_id: 0xFFF1,
      product_id: 0x8001

    endpoint 1, device_type: 0x0100 do
      cluster(MatterEx.Cluster.OnOff)
    end
  end

  # ── Helpers ──────────────────────────────────────────────────────

  defp seed_acl(device, subject, privilege \\ 5) do
    acl_name = device.__process_name__(0, :access_control)

    entry = %{
      privilege: privilege,
      auth_mode: 2,
      subjects: [subject],
      targets: nil,
      fabric_index: 1
    }

    GenServer.call(acl_name, {:write_attribute, :acl, [entry]})
  end

  defp new_handler(opts \\ []) do
    device = Keyword.get(opts, :device)

    MessageHandler.new(
      device: device,
      passcode: @passcode,
      salt: @salt,
      iterations: @iterations,
      local_session_id: 1
    )
  end

  defp new_commissioner do
    PASE.new_commissioner(passcode: @passcode, local_session_id: 2)
  end

  # Build a plaintext frame for PASE message
  defp build_pase_frame(opcode_name, payload, exchange_id, opts \\ []) do
    counter = Keyword.get(opts, :counter, 0)

    header = %Header{
      session_id: 0,
      message_counter: counter,
      privacy: false,
      session_type: :unicast
    }

    opcode_num = ProtocolID.opcode(:secure_channel, opcode_name)

    proto = %ProtoHeader{
      initiator: true,
      opcode: opcode_num,
      exchange_id: exchange_id,
      protocol_id: 0x0000,
      payload: payload
    }

    IO.iodata_to_binary(MessageCodec.encode(header, proto))
  end

  # Run the full PASE handshake, returning {comm_session, handler}
  defp run_pase_handshake(handler) do
    comm = new_commissioner()
    exchange_id = 1

    # Step 1: Commissioner sends PBKDFParamRequest
    {:send, :pbkdf_param_request, req_payload, comm} = PASE.initiate(comm)
    frame = build_pase_frame(:pbkdf_param_request, req_payload, exchange_id, counter: 0)
    {actions, handler} = MessageHandler.handle_frame(handler, frame)
    [{:send, resp_frame}] = actions

    # Step 2: Commissioner processes PBKDFParamResponse
    {:ok, resp_msg} = MessageCodec.decode(resp_frame)

    {:send, :pase_pake1, pake1_payload, comm} =
      PASE.handle(comm, :pbkdf_param_response, resp_msg.proto.payload)

    # Step 3: Pake1
    frame = build_pase_frame(:pase_pake1, pake1_payload, exchange_id, counter: 1)
    {actions, handler} = MessageHandler.handle_frame(handler, frame)
    [{:send, pake2_frame}] = actions

    # Step 4: Commissioner processes Pake2
    {:ok, pake2_msg} = MessageCodec.decode(pake2_frame)

    {:send, :pase_pake3, pake3_payload, comm} =
      PASE.handle(comm, :pase_pake2, pake2_msg.proto.payload)

    # Step 5: Pake3
    frame = build_pase_frame(:pase_pake3, pake3_payload, exchange_id, counter: 2)
    {actions, handler} = MessageHandler.handle_frame(handler, frame)

    [{:send, sr_frame}, {:session_established, session_id}] = actions
    assert session_id == 1

    # Step 6: Commissioner processes StatusReport
    {:ok, sr_msg} = MessageCodec.decode(sr_frame)

    {:established, comm_session, _comm} =
      PASE.handle(comm, :status_report, sr_msg.proto.payload)

    {comm_session, handler}
  end

  # Helper: complete the subscribe two-phase flow by sending StatusResponse
  # and receiving the SubscribeResponse. `priming_msg` is the decrypted priming
  # ReportData message from the first phase.
  defp complete_subscribe(comm_session, handler, priming_msg, exchange_id) do
    status_resp = IM.encode(%IM.StatusResponse{status: 0})

    status_proto = %ProtoHeader{
      initiator: true,
      needs_ack: true,
      ack_counter: priming_msg.header.message_counter,
      opcode: ProtocolID.opcode(:interaction_model, :status_response),
      exchange_id: exchange_id,
      protocol_id: ProtocolID.protocol_id(:interaction_model),
      payload: status_resp
    }

    {status_frame, comm_session} = SecureChannel.seal(comm_session, status_proto)
    {actions, handler} = MessageHandler.handle_frame(handler, status_frame)
    [{:send, sub_resp_frame} | _] = actions
    {:ok, _sub_msg, comm_session} = SecureChannel.open(comm_session, sub_resp_frame)
    {comm_session, handler}
  end

  # Subscribe and complete both phases: the priming ReportData, then the
  # StatusResponse that releases the SubscribeResponse.
  #
  # A subscription is not established until phase 2 — the publisher only sends
  # the SubscribeResponse once the priming report is acknowledged — so a test
  # that reports on a subscription has to get it into that state first. Stopping
  # after phase 1 leaves the priming report outstanding, which is a state no real
  # controller reaches.
  defp subscribe_and_complete(comm_session, handler, opts) do
    exchange_id = Keyword.get(opts, :exchange_id, 1)

    sub_req =
      IM.encode(%IM.SubscribeRequest{
        attribute_paths: Keyword.fetch!(opts, :attribute_paths),
        min_interval: Keyword.fetch!(opts, :min_interval),
        max_interval: Keyword.fetch!(opts, :max_interval)
      })

    proto = %ProtoHeader{
      initiator: true,
      needs_ack: true,
      opcode: ProtocolID.opcode(:interaction_model, :subscribe_request),
      exchange_id: exchange_id,
      protocol_id: ProtocolID.protocol_id(:interaction_model),
      payload: sub_req
    }

    {frame, comm_session} = SecureChannel.seal(comm_session, proto)
    {actions, handler} = MessageHandler.handle_frame(handler, frame)
    [{:send, priming_frame} | _] = actions
    {:ok, priming_msg, comm_session} = SecureChannel.open(comm_session, priming_frame)

    # Acks until the SubscribeResponse rather than once: a wildcard priming report
    # chunks, and the transaction isn't complete — nor the serialization guard
    # released — until the last chunk is acknowledged.
    {_sub_resp, comm_session, handler} =
      ack_until_subscribe_response(comm_session, handler, priming_msg, exchange_id)

    {priming_msg, comm_session, handler}
  end

  defp ack_until_subscribe_response(comm_session, handler, msg, exchange_id, limit \\ 100)

  defp ack_until_subscribe_response(_comm_session, _handler, _msg, _exchange_id, 0) do
    flunk("SubscribeResponse was not sent after ACKing chunked ReportData")
  end

  defp ack_until_subscribe_response(comm_session, handler, msg, exchange_id, limit) do
    status_resp = IM.encode(%IM.StatusResponse{status: 0})

    status_proto = %ProtoHeader{
      initiator: true,
      needs_ack: true,
      ack_counter: msg.header.message_counter,
      opcode: ProtocolID.opcode(:interaction_model, :status_response),
      exchange_id: exchange_id,
      protocol_id: ProtocolID.protocol_id(:interaction_model),
      payload: status_resp
    }

    {status_frame, comm_session} = SecureChannel.seal(comm_session, status_proto)
    {actions, handler} = MessageHandler.handle_frame(handler, status_frame)
    [{:send, resp_frame} | _] = Enum.filter(actions, &match?({:send, _}, &1))
    {:ok, next_msg, comm_session} = SecureChannel.open(comm_session, resp_frame)

    case ProtocolID.opcode_name(next_msg.proto.protocol_id, next_msg.proto.opcode) do
      :subscribe_response ->
        {:ok, sub_resp} = IM.decode(:subscribe_response, next_msg.proto.payload)
        {sub_resp, comm_session, handler}

      :report_data ->
        ack_until_subscribe_response(comm_session, handler, next_msg, exchange_id, limit - 1)
    end
  end

  # Push a subscription's last_sent_at back in time to simulate max_interval
  # elapsing without waiting real seconds.
  defp backdate_last_sent(handler, session_id, sub_id, seconds) do
    entry = handler.sessions[session_id]
    mgr = entry.subscription_mgr
    sub = Map.update!(mgr.subscriptions[sub_id], :last_sent_at, &(&1 - seconds))
    mgr = %{mgr | subscriptions: Map.put(mgr.subscriptions, sub_id, sub)}
    %{handler | sessions: Map.put(handler.sessions, session_id, %{entry | subscription_mgr: mgr})}
  end

  # Make a subscription due for the next check_subscriptions by backdating its
  # last_report_at (the poll otherwise waits out the min-interval check cadence).
  # Leaves last_sent_at untouched, so change detection is exercised.
  defp force_due(handler, session_id, sub_id) do
    entry = handler.sessions[session_id]
    mgr = entry.subscription_mgr
    sub = Map.update!(mgr.subscriptions[sub_id], :last_report_at, &(&1 - 3600))
    mgr = %{mgr | subscriptions: Map.put(mgr.subscriptions, sub_id, sub)}
    %{handler | sessions: Map.put(handler.sessions, session_id, %{entry | subscription_mgr: mgr})}
  end

  # Subscribe and complete the two-phase handshake, returning the live session.
  defp subscribed(comm_session, handler, opts) do
    sub_req =
      IM.encode(%IM.SubscribeRequest{
        attribute_paths: [%{endpoint: 1, cluster: 6, attribute: 0}],
        min_interval: Keyword.get(opts, :min_interval, 0),
        max_interval: Keyword.get(opts, :max_interval, 60)
      })

    proto = %ProtoHeader{
      initiator: true,
      needs_ack: true,
      opcode: ProtocolID.opcode(:interaction_model, :subscribe_request),
      exchange_id: 1,
      protocol_id: ProtocolID.protocol_id(:interaction_model),
      payload: sub_req
    }

    {frame, comm_session} = SecureChannel.seal(comm_session, proto)
    {actions, handler} = MessageHandler.handle_frame(handler, frame)
    [{:send, resp} | _] = actions
    {:ok, msg, comm_session} = SecureChannel.open(comm_session, resp)
    complete_subscribe(comm_session, handler, msg, 1)
  end

  # ── Report serialization ────────────────────────────────────────

  # Enough attribute payload in one cluster to push a report past the datagram
  # limit across *several* attributes. In the field that shape comes from
  # OperationalCredentials: adding a fabric rewrites nocs, fabrics and
  # trusted_root_certificates together, which measures over 1 KB for one fabric
  # and grows with each. Reproducing it through a real commissioning flow would
  # need a CASE session, since two of those three are fabric-scoped.
  defmodule BulkCluster do
    use MatterEx.Cluster, id: 0xFFF1_0001, name: :bulk

    attribute(0x0000, :blob_a, :string, default: "", writable: true)
    attribute(0x0001, :blob_b, :string, default: "", writable: true)
    attribute(0x0002, :blob_c, :string, default: "", writable: true)
  end

  defmodule BulkDevice do
    use MatterEx.Device,
      vendor_name: "TestCo",
      product_name: "Bulk",
      vendor_id: 0xFFF1,
      product_id: 0x8001

    endpoint 1, device_type: 0x0100 do
      cluster(MatterEx.MessageHandlerTest.BulkCluster)
    end
  end

  describe "chunking an ongoing subscription report" do
    setup do
      start_supervised!(BulkDevice)

      handler = new_handler(device: BulkDevice)
      {comm_session, handler} = run_pase_handshake(handler)
      %{handler: handler, comm_session: comm_session}
    end

    test "an ongoing report too large for one datagram is chunked", %{
      handler: handler,
      comm_session: comm_session
    } do
      # A subscription report after the priming one is sent on an exchange the
      # device opens, and went out whole however big it was. Over the datagram
      # limit that is a message the subscriber never receives — and since the
      # in-flight guard is released by the acknowledgement, the subscription then
      # goes quiet until MRP gives up on it.
      {handler, comm_session} =
        subscribe(handler, comm_session, [%{endpoint: 1, cluster: 0xFFF1_0001}])

      bulk = BulkDevice.__process_name__(1, :bulk)

      for attr <- [:blob_a, :blob_b, :blob_c] do
        :ok = GenServer.call(bulk, {:write_attribute, attr, String.duplicate("x", 500)})
      end

      {actions, handler} = MessageHandler.report_targets(handler, [{1, 0xFFF1_0001}])

      assert [{:send, _session_id, frame}] = Enum.filter(actions, &match?({:send, _, _}, &1))
      {:ok, chunk1, comm_session} = SecureChannel.open(comm_session, frame)
      {:ok, report1} = IM.decode(:report_data, chunk1.proto.payload)

      assert report1.more_chunked_messages,
             "an ongoing report of #{byte_size(chunk1.proto.payload)}B went out unchunked"

      refute report1.suppress_response,
             "a suppressed chunk is never answered, so the rest of the report never goes out"

      assert MatterEx.IM.SubscriptionManager.in_flight?(handler.sessions[1].subscription_mgr, 1)

      # The subscriber's Status Response pulls the next chunk. It has to go out
      # as the initiator: the device opened this exchange, unlike the priming
      # report's.
      {status_frame, _comm_session} =
        SecureChannel.seal(comm_session, status_response(chunk1, chunk1.proto.exchange_id))

      {actions, handler} = MessageHandler.handle_frame(handler, status_frame)

      assert [{:send, chunk2_frame} | _] = Enum.filter(actions, &match?({:send, _}, &1))
      {:ok, chunk2, _} = SecureChannel.open(comm_session, chunk2_frame)

      assert chunk2.proto.initiator,
             "chunk 2 claims the responder side of an exchange the device initiated; the " <>
               "subscriber drops it and the report stops here"

      assert chunk2.proto.exchange_id == chunk1.proto.exchange_id

      assert MatterEx.IM.SubscriptionManager.in_flight?(handler.sessions[1].subscription_mgr, 1),
             "guard released mid-chunk-sequence"
    end

    test "a report that fits is still sent whole and suppresses the response", %{
      handler: handler,
      comm_session: comm_session
    } do
      # The chunking path must not change the ordinary case: one message, no
      # pending chunks, and no Status Response asked for.
      {handler, comm_session} =
        subscribe(handler, comm_session, [%{endpoint: 1, cluster: 0xFFF1_0001}])

      bulk = BulkDevice.__process_name__(1, :bulk)
      :ok = GenServer.call(bulk, {:write_attribute, :blob_a, "small"})

      {actions, handler} = MessageHandler.report_targets(handler, [{1, 0xFFF1_0001}])

      assert [{:send, _session_id, frame}] = Enum.filter(actions, &match?({:send, _, _}, &1))
      {:ok, msg, _} = SecureChannel.open(comm_session, frame)
      {:ok, report} = IM.decode(:report_data, msg.proto.payload)

      refute report.more_chunked_messages
      assert report.suppress_response
      assert handler.sessions[1].exchange_mgr.pending_chunks == %{}
    end

    defp status_response(acked_msg, exchange_id) do
      %ProtoHeader{
        initiator: false,
        needs_ack: true,
        ack_counter: acked_msg.header.message_counter,
        opcode: ProtocolID.opcode(:interaction_model, :status_response),
        exchange_id: exchange_id,
        protocol_id: ProtocolID.protocol_id(:interaction_model),
        payload: IM.encode(%IM.StatusResponse{status: 0})
      }
    end

    # Subscribe and complete the handshake, so what follows is an *ongoing*
    # report on a settled subscription with the guard clear.
    defp subscribe(handler, comm_session, paths) do
      request = %IM.SubscribeRequest{attribute_paths: paths, min_interval: 0, max_interval: 60}

      proto = %ProtoHeader{
        initiator: true,
        needs_ack: true,
        opcode: ProtocolID.opcode(:interaction_model, :subscribe_request),
        exchange_id: 1,
        protocol_id: ProtocolID.protocol_id(:interaction_model),
        payload: IM.encode(request)
      }

      {frame, comm_session} = SecureChannel.seal(comm_session, proto)
      {actions, handler} = MessageHandler.handle_frame(handler, frame)
      [{:send, priming_frame} | _] = actions
      {:ok, priming_msg, comm_session} = SecureChannel.open(comm_session, priming_frame)

      {status_frame, comm_session} =
        SecureChannel.seal(comm_session, status_response(priming_msg, 1))

      {_actions, handler} = MessageHandler.handle_frame(handler, status_frame)

      refute MatterEx.IM.SubscriptionManager.in_flight?(handler.sessions[1].subscription_mgr, 1),
             "subscribe handshake left a report outstanding"

      {handler, comm_session}
    end
  end

  describe "report serialization (§8.5)" do
    setup do
      start_supervised!(TestLight)

      handler = new_handler(device: TestLight)
      {comm_session, handler} = run_pase_handshake(handler)
      %{handler: handler, comm_session: comm_session}
    end

    test "the priming report holds the guard until it is acknowledged", %{
      handler: handler,
      comm_session: comm_session
    } do
      # Phase 1 only: the priming ReportData is out and un-acked. It is a Report
      # transaction, so §8.5 forbids starting another until it completes — a
      # change inside that round trip must not produce a second one.
      sub_req =
        IM.encode(%IM.SubscribeRequest{
          attribute_paths: [%{endpoint: 1, cluster: 6, attribute: 0}],
          min_interval: 0,
          max_interval: 60
        })

      proto = %ProtoHeader{
        initiator: true,
        needs_ack: true,
        opcode: ProtocolID.opcode(:interaction_model, :subscribe_request),
        exchange_id: 1,
        protocol_id: ProtocolID.protocol_id(:interaction_model),
        payload: sub_req
      }

      {frame, comm_session} = SecureChannel.seal(comm_session, proto)
      {actions, handler} = MessageHandler.handle_frame(handler, frame)
      [{:send, priming_frame} | _] = actions
      {:ok, priming_msg, comm_session} = SecureChannel.open(comm_session, priming_frame)

      assert MatterEx.IM.SubscriptionManager.in_flight?(handler.sessions[1].subscription_mgr, 1)

      on_off = TestLight.__process_name__(1, :on_off)
      :ok = GenServer.call(on_off, {:write_attribute, :on_off, true})
      {actions, handler} = MessageHandler.report_targets(handler, [{1, 6}])

      assert Enum.filter(actions, &match?({:send, _, _}, &1)) == [],
             "a change during the priming round trip started a second Report transaction"

      # Acknowledging the priming report releases the guard, and the change held
      # during the round trip goes out — alongside the SubscribeResponse that
      # phase 2 sends. (The subscription is immediately in flight again, for the
      # report just released, which is the point of the guard.)
      status_proto = %ProtoHeader{
        initiator: true,
        needs_ack: true,
        ack_counter: priming_msg.header.message_counter,
        opcode: ProtocolID.opcode(:interaction_model, :status_response),
        exchange_id: 1,
        protocol_id: ProtocolID.protocol_id(:interaction_model),
        payload: IM.encode(%IM.StatusResponse{status: 0})
      }

      {status_frame, _comm_session} = SecureChannel.seal(comm_session, status_proto)
      {ack_actions, _handler} = MessageHandler.handle_frame(handler, status_frame)

      # The three-tuple shape is load-bearing: a released report is
      # `{:send, session_id, frame}` while the SubscribeResponse phase 2 emits is
      # `{:send, frame}`. Filtering shape-agnostically here would match the
      # SubscribeResponse and pass unconditionally.
      assert Enum.filter(ack_actions, &match?({:send, _, _}, &1)) != [],
             "the change held during the priming round trip was never sent"
    end

    test "a guard taken for the priming report is bound to something that can release it", %{
      handler: handler,
      comm_session: comm_session
    } do
      # mark_in_flight/2 happens during subscribe setup; the only thing that
      # clears it is an ack matched through exchange_to_sub. If the two ever come
      # apart the subscription goes silent for its whole life, with no symptom.
      sub_req =
        IM.encode(%IM.SubscribeRequest{
          attribute_paths: [%{endpoint: 1, cluster: 6, attribute: 0}],
          min_interval: 0,
          max_interval: 60
        })

      proto = %ProtoHeader{
        initiator: true,
        needs_ack: true,
        opcode: ProtocolID.opcode(:interaction_model, :subscribe_request),
        exchange_id: 1,
        protocol_id: ProtocolID.protocol_id(:interaction_model),
        payload: sub_req
      }

      {frame, comm_session} = SecureChannel.seal(comm_session, proto)
      {actions, handler} = MessageHandler.handle_frame(handler, frame)
      [{:send, priming_frame} | _] = actions
      {:ok, priming_msg, _comm_session} = SecureChannel.open(comm_session, priming_frame)

      entry = handler.sessions[1]

      assert MatterEx.IM.SubscriptionManager.in_flight?(entry.subscription_mgr, 1)

      assert entry.exchange_to_sub[priming_msg.header.message_counter] == 1,
             "the guard is held but no acknowledgement can release it"
    end

    test "a chunked priming report holds the guard past its first chunk", %{
      handler: handler,
      comm_session: comm_session
    } do
      # A wildcard subscription chunks, and a chunked report is one Report
      # transaction spread over several messages. Releasing on the first chunk's
      # ack would drop the guard mid-sequence — and flush any change held during
      # chunk 1 into the middle of the remaining chunks.
      sub_req =
        IM.encode(%IM.SubscribeRequest{
          attribute_paths: [%{}],
          min_interval: 0,
          max_interval: 60
        })

      proto = %ProtoHeader{
        initiator: true,
        needs_ack: true,
        opcode: ProtocolID.opcode(:interaction_model, :subscribe_request),
        exchange_id: 1,
        protocol_id: ProtocolID.protocol_id(:interaction_model),
        payload: sub_req
      }

      {frame, comm_session} = SecureChannel.seal(comm_session, proto)
      {actions, handler} = MessageHandler.handle_frame(handler, frame)
      [{:send, priming_frame} | _] = actions
      {:ok, chunk1, comm_session} = SecureChannel.open(comm_session, priming_frame)

      {:ok, chunk1_report} = IM.decode(:report_data, chunk1.proto.payload)
      assert chunk1_report.more_chunked_messages, "expected a chunked priming report"

      # Ack chunk 1 only.
      status_proto = %ProtoHeader{
        initiator: true,
        needs_ack: true,
        ack_counter: chunk1.header.message_counter,
        opcode: ProtocolID.opcode(:interaction_model, :status_response),
        exchange_id: 1,
        protocol_id: ProtocolID.protocol_id(:interaction_model),
        payload: IM.encode(%IM.StatusResponse{status: 0})
      }

      {status_frame, _comm_session} = SecureChannel.seal(comm_session, status_proto)
      {_actions, handler} = MessageHandler.handle_frame(handler, status_frame)

      assert MatterEx.IM.SubscriptionManager.in_flight?(handler.sessions[1].subscription_mgr, 1),
             "guard released mid-chunk-sequence: a change now would interleave a new " <>
               "Report transaction with the remaining priming chunks"
    end

    test "check_subscriptions must not start a report while one is in flight", %{
      handler: handler,
      comm_session: comm_session
    } do
      {_priming, _comm_session, handler} =
        subscribe_and_complete(comm_session, handler,
          attribute_paths: [%{endpoint: 1, cluster: 6, attribute: 0}],
          min_interval: 0,
          max_interval: 60
        )

      # The push path filtered on in_flight? before dispatching; the poll path did
      # not. Reachable in production: change → push report → ack lost or slow →
      # second change → poll tick while MRP is still retrying → second Report
      # transaction. The max_interval report routes through here too.
      on_off = TestLight.__process_name__(1, :on_off)
      GenServer.call(on_off, {:write_attribute, :on_off, true})
      {actions, handler} = MessageHandler.report_targets(handler, [{1, 6}])
      assert Enum.any?(actions, &match?({:send, _, _}, &1)), "expected a pushed report"

      assert MatterEx.IM.SubscriptionManager.in_flight?(
               handler.sessions[1].subscription_mgr,
               1
             )

      GenServer.call(on_off, {:write_attribute, :on_off, false})
      handler = force_due(handler, 1, 1)
      {poll_actions, _handler} = MessageHandler.check_subscriptions(handler)

      sends = Enum.filter(poll_actions, &match?({:send, _, _}, &1))

      assert sends == [],
             "check_subscriptions started #{length(sends)} Report transaction(s) while one was in flight"
    end
  end

  # ── PASE via MessageHandler ─────────────────────────────────────

  describe "PASE via MessageHandler" do
    test "full PASE handshake produces session" do
      handler = new_handler()
      {comm_session, handler} = run_pase_handshake(handler)

      # Session is stored in handler
      assert Map.has_key?(handler.sessions, 1)

      # Commissioner has matching keys
      device_entry = handler.sessions[1]
      assert device_entry.session.encrypt_key == comm_session.decrypt_key
      assert device_entry.session.decrypt_key == comm_session.encrypt_key
    end

    test "PBKDFParamRequest returns PBKDFParamResponse frame" do
      handler = new_handler()
      comm = new_commissioner()

      {:send, :pbkdf_param_request, req_payload, _comm} = PASE.initiate(comm)
      frame = build_pase_frame(:pbkdf_param_request, req_payload, 1)

      {actions, handler} = MessageHandler.handle_frame(handler, frame)

      assert [{:send, resp_frame}] = actions
      {:ok, msg} = MessageCodec.decode(resp_frame)
      assert msg.header.session_id == 0
      assert msg.proto.opcode == ProtocolID.opcode(:secure_channel, :pbkdf_param_response)
      assert msg.proto.exchange_id == 1
      assert msg.proto.initiator == false

      # PASE state advanced
      assert handler.pase.state == :pbkdf_sent
    end

    test "wrong passcode causes error at Pake3" do
      handler = new_handler()

      # Commissioner with wrong passcode
      comm = PASE.new_commissioner(passcode: 12_345_678, local_session_id: 2)

      {:send, :pbkdf_param_request, req_payload, comm} = PASE.initiate(comm)
      frame = build_pase_frame(:pbkdf_param_request, req_payload, 1, counter: 0)
      {[{:send, resp_frame}], handler} = MessageHandler.handle_frame(handler, frame)

      {:ok, resp_msg} = MessageCodec.decode(resp_frame)

      {:send, :pase_pake1, pake1_payload, comm} =
        PASE.handle(comm, :pbkdf_param_response, resp_msg.proto.payload)

      frame = build_pase_frame(:pase_pake1, pake1_payload, 1, counter: 1)
      {[{:send, pake2_frame}], handler} = MessageHandler.handle_frame(handler, frame)

      {:ok, pake2_msg} = MessageCodec.decode(pake2_frame)

      # Commissioner fails at Pake2 verification (wrong passcode)
      assert {:error, :confirmation_failed} =
               PASE.handle(comm, :pase_pake2, pake2_msg.proto.payload)

      # No session established
      assert handler.sessions == %{}
    end
  end

  # ── Encrypted IM after PASE ─────────────────────────────────────

  describe "encrypted IM after PASE" do
    setup do
      start_supervised!(TestLight)

      handler = new_handler(device: TestLight)
      {comm_session, handler} = run_pase_handshake(handler)
      %{handler: handler, comm_session: comm_session}
    end

    test "ReadRequest → encrypted ReportData", %{handler: handler, comm_session: comm_session} do
      # Commissioner builds encrypted ReadRequest
      read_req =
        IM.encode(%IM.ReadRequest{
          attribute_paths: [%{endpoint: 1, cluster: 6, attribute: 0}],
          fabric_filtered: true
        })

      proto = %ProtoHeader{
        initiator: true,
        needs_ack: true,
        opcode: ProtocolID.opcode(:interaction_model, :read_request),
        exchange_id: 1,
        protocol_id: ProtocolID.protocol_id(:interaction_model),
        payload: read_req
      }

      {frame, comm_session} = SecureChannel.seal(comm_session, proto)

      # Handler processes encrypted frame
      {actions, _handler} = MessageHandler.handle_frame(handler, frame)

      # Should get send + schedule_mrp actions
      send_actions = Enum.filter(actions, &match?({:send, _}, &1))
      assert length(send_actions) == 1

      [{:send, resp_frame}] = send_actions

      # Commissioner decrypts response
      {:ok, msg, _comm_session} = SecureChannel.open(comm_session, resp_frame)
      assert msg.proto.opcode == ProtocolID.opcode(:interaction_model, :report_data)

      {:ok, report} = IM.decode(:report_data, msg.proto.payload)
      assert %IM.ReportData{} = report
      assert length(report.attribute_reports) == 1
    end

    test "InvokeRequest → InvokeResponse", %{handler: handler, comm_session: comm_session} do
      invoke_req =
        IM.encode(%IM.InvokeRequest{
          invoke_requests: [
            %{path: %{endpoint: 1, cluster: 6, command: 1}, fields: nil}
          ]
        })

      proto = %ProtoHeader{
        initiator: true,
        needs_ack: true,
        opcode: ProtocolID.opcode(:interaction_model, :invoke_request),
        exchange_id: 2,
        protocol_id: ProtocolID.protocol_id(:interaction_model),
        payload: invoke_req
      }

      {frame, comm_session} = SecureChannel.seal(comm_session, proto)
      {actions, _handler} = MessageHandler.handle_frame(handler, frame)

      [{:send, resp_frame} | _rest] = actions
      {:ok, msg, _comm_session} = SecureChannel.open(comm_session, resp_frame)
      assert msg.proto.opcode == ProtocolID.opcode(:interaction_model, :invoke_response)
    end

    test "standalone ACK sent for message with no response", %{
      handler: handler,
      comm_session: comm_session
    } do
      # Send a ReportData (opcode 0x05) — a response-type message with no reply expected
      # This triggers the :no_response path which produces a standalone ACK
      report = IM.encode(%IM.ReportData{attribute_reports: []})

      proto = %ProtoHeader{
        initiator: true,
        needs_ack: true,
        opcode: ProtocolID.opcode(:interaction_model, :report_data),
        exchange_id: 99,
        protocol_id: ProtocolID.protocol_id(:interaction_model),
        payload: report
      }

      {frame, comm_session} = SecureChannel.seal(comm_session, proto)
      {actions, _handler} = MessageHandler.handle_frame(handler, frame)

      # Should get a standalone ACK frame (no content reply)
      send_actions = Enum.filter(actions, &match?({:send, _}, &1))
      assert length(send_actions) == 1

      [{:send, ack_frame}] = send_actions
      {:ok, msg, _comm_session} = SecureChannel.open(comm_session, ack_frame)

      # Verify it's a standalone ACK
      assert msg.proto.opcode == ProtocolID.opcode(:secure_channel, :standalone_ack)
      assert msg.proto.protocol_id == ProtocolID.protocol_id(:secure_channel)
      assert msg.proto.exchange_id == 99
      assert msg.proto.initiator == false
      assert msg.proto.needs_ack == false
      assert msg.proto.payload == <<>>
    end

    test "multiple IM round trips", %{handler: handler, comm_session: comm_session} do
      # Send 3 sequential ReadRequests
      {comm_session, handler} =
        Enum.reduce(1..3, {comm_session, handler}, fn i, {cs, h} ->
          read_req =
            IM.encode(%IM.ReadRequest{
              attribute_paths: [%{endpoint: 1, cluster: 6, attribute: 0}]
            })

          proto = %ProtoHeader{
            initiator: true,
            needs_ack: true,
            opcode: ProtocolID.opcode(:interaction_model, :read_request),
            exchange_id: i,
            protocol_id: ProtocolID.protocol_id(:interaction_model),
            payload: read_req
          }

          {frame, cs} = SecureChannel.seal(cs, proto)
          {actions, h} = MessageHandler.handle_frame(h, frame)

          [{:send, resp_frame} | _] = actions
          {:ok, _msg, cs} = SecureChannel.open(cs, resp_frame)
          {cs, h}
        end)

      # All worked — no crash, sessions intact
      assert Map.has_key?(handler.sessions, 1)
      assert comm_session.counter != nil
    end
  end

  # ── Subscribe via MessageHandler ───────────────────────────────

  describe "subscribe via MessageHandler" do
    setup do
      start_supervised!(TestLight)

      handler = new_handler(device: TestLight)
      {comm_session, handler} = run_pase_handshake(handler)
      %{handler: handler, comm_session: comm_session}
    end

    test "SubscribeRequest → priming ReportData → StatusResponse → SubscribeResponse",
         %{handler: handler, comm_session: comm_session} do
      sub_req =
        IM.encode(%IM.SubscribeRequest{
          attribute_paths: [%{endpoint: 1, cluster: 6, attribute: 0}],
          min_interval: 0,
          max_interval: 60
        })

      proto = %ProtoHeader{
        initiator: true,
        needs_ack: true,
        opcode: ProtocolID.opcode(:interaction_model, :subscribe_request),
        exchange_id: 1,
        protocol_id: ProtocolID.protocol_id(:interaction_model),
        payload: sub_req
      }

      {frame, comm_session} = SecureChannel.seal(comm_session, proto)
      {actions, handler} = MessageHandler.handle_frame(handler, frame)

      # Phase 1: priming ReportData
      send_actions = Enum.filter(actions, &match?({:send, _}, &1))
      assert length(send_actions) == 1

      [{:send, resp_frame}] = send_actions
      {:ok, msg, comm_session} = SecureChannel.open(comm_session, resp_frame)
      assert msg.proto.opcode == ProtocolID.opcode(:interaction_model, :report_data)

      {:ok, report} = IM.decode(:report_data, msg.proto.payload)
      assert report.subscription_id == 1

      # Phase 2: send StatusResponse to ACK the priming report
      status_resp = IM.encode(%IM.StatusResponse{status: 0})

      status_proto = %ProtoHeader{
        initiator: true,
        needs_ack: true,
        ack_counter: msg.header.message_counter,
        opcode: ProtocolID.opcode(:interaction_model, :status_response),
        exchange_id: 1,
        protocol_id: ProtocolID.protocol_id(:interaction_model),
        payload: status_resp
      }

      {status_frame, comm_session} = SecureChannel.seal(comm_session, status_proto)
      {actions2, handler} = MessageHandler.handle_frame(handler, status_frame)

      # Phase 3: SubscribeResponse
      send_actions2 = Enum.filter(actions2, &match?({:send, _}, &1))
      assert length(send_actions2) == 1

      [{:send, sub_resp_frame}] = send_actions2
      {:ok, sub_msg, _comm_session} = SecureChannel.open(comm_session, sub_resp_frame)
      assert sub_msg.proto.opcode == ProtocolID.opcode(:interaction_model, :subscribe_response)

      {:ok, sub_resp} = IM.decode(:subscribe_response, sub_msg.proto.payload)
      assert sub_resp.subscription_id == 1
      assert sub_resp.max_interval == 60

      # Subscription is stored in session entry
      entry = handler.sessions[1]
      assert MatterEx.IM.SubscriptionManager.active?(entry.subscription_mgr)
    end

    test "multiple subscriptions get incrementing IDs",
         %{handler: handler, comm_session: comm_session} do
      # First subscription — phase 1: priming ReportData
      sub_req1 =
        IM.encode(%IM.SubscribeRequest{
          attribute_paths: [%{endpoint: 1, cluster: 6, attribute: 0}],
          min_interval: 0,
          max_interval: 30
        })

      proto1 = %ProtoHeader{
        initiator: true,
        needs_ack: true,
        opcode: ProtocolID.opcode(:interaction_model, :subscribe_request),
        exchange_id: 1,
        protocol_id: ProtocolID.protocol_id(:interaction_model),
        payload: sub_req1
      }

      {frame1, comm_session} = SecureChannel.seal(comm_session, proto1)
      {actions1, handler} = MessageHandler.handle_frame(handler, frame1)
      [{:send, resp1} | _] = actions1
      {:ok, msg1, comm_session} = SecureChannel.open(comm_session, resp1)
      {:ok, report1} = IM.decode(:report_data, msg1.proto.payload)
      assert report1.subscription_id == 1

      # First subscription — phase 2: StatusResponse → SubscribeResponse
      {comm_session, handler} = complete_subscribe(comm_session, handler, msg1, 1)

      # Second subscription — phase 1: priming ReportData
      sub_req2 =
        IM.encode(%IM.SubscribeRequest{
          attribute_paths: [%{endpoint: 1, cluster: 6, attribute: 0}],
          min_interval: 5,
          max_interval: 120
        })

      proto2 = %ProtoHeader{
        initiator: true,
        needs_ack: true,
        opcode: ProtocolID.opcode(:interaction_model, :subscribe_request),
        exchange_id: 2,
        protocol_id: ProtocolID.protocol_id(:interaction_model),
        payload: sub_req2
      }

      {frame2, comm_session} = SecureChannel.seal(comm_session, proto2)
      {actions2, handler} = MessageHandler.handle_frame(handler, frame2)
      [{:send, resp2} | _] = actions2
      {:ok, msg2, comm_session} = SecureChannel.open(comm_session, resp2)
      {:ok, report2} = IM.decode(:report_data, msg2.proto.payload)
      assert report2.subscription_id == 2

      # Second subscription — phase 2: StatusResponse → SubscribeResponse
      {_comm_session, handler} = complete_subscribe(comm_session, handler, msg2, 2)

      # Both subscriptions stored
      entry = handler.sessions[1]
      subs = MatterEx.IM.SubscriptionManager.subscriptions(entry.subscription_mgr)
      assert length(subs) == 2
    end

    test "check_subscriptions sends report when values change",
         %{handler: handler, comm_session: comm_session} do
      {_priming_msg, comm_session, handler} =
        subscribe_and_complete(comm_session, handler,
          attribute_paths: [%{endpoint: 1, cluster: 6, attribute: 0}],
          min_interval: 0,
          max_interval: 60
        )

      # First check after priming — no duplicate report for already-sent values.
      handler = force_due(handler, 1, 1)
      {actions, handler} = MessageHandler.check_subscriptions(handler)
      send_actions = Enum.filter(actions, &match?({:send, _, _}, &1))
      assert send_actions == []

      on_off_name = TestLight.__process_name__(1, :on_off)
      :ok = GenServer.call(on_off_name, {:write_attribute, :on_off, true})

      handler = force_due(handler, 1, 1)
      {actions, _handler} = MessageHandler.check_subscriptions(handler)
      [{:send, _session_id, report_frame}] = Enum.filter(actions, &match?({:send, _, _}, &1))
      {:ok, msg, _comm_session} = SecureChannel.open(comm_session, report_frame)
      assert msg.proto.opcode == ProtocolID.opcode(:interaction_model, :report_data)

      {:ok, report} = IM.decode(:report_data, msg.proto.payload)
      assert report.subscription_id == 1

      assert [
               {:data,
                %{
                  path: %{endpoint: 1, cluster: 6, attribute: 0},
                  value: true
                }}
             ] = report.attribute_reports
    end

    test "wildcard subscription reports include only changed attributes",
         %{handler: handler, comm_session: comm_session} do
      {priming_msg, comm_session, handler} =
        subscribe_and_complete(comm_session, handler,
          attribute_paths: [%{}],
          min_interval: 0,
          max_interval: 60
        )

      {:ok, priming_report} = IM.decode(:report_data, priming_msg.proto.payload)

      assert priming_report.subscription_id == 1
      assert priming_report.attribute_reports != []

      entry = handler.sessions[1]
      [subscription] = MatterEx.IM.SubscriptionManager.subscriptions(entry.subscription_mgr)
      assert subscription.paths == [%{}]

      handler = force_due(handler, 1, 1)
      {actions, handler} = MessageHandler.check_subscriptions(handler)
      assert Enum.filter(actions, &match?({:send, _, _}, &1)) == []

      on_off_name = TestLight.__process_name__(1, :on_off)
      :ok = GenServer.call(on_off_name, {:write_attribute, :on_off, true})

      handler = force_due(handler, 1, 1)
      {actions, _handler} = MessageHandler.check_subscriptions(handler)
      [{:send, _session_id, report_frame}] = Enum.filter(actions, &match?({:send, _, _}, &1))

      {:ok, msg, _comm_session} = SecureChannel.open(comm_session, report_frame)
      {:ok, report} = IM.decode(:report_data, msg.proto.payload)

      assert [
               {:data,
                %{
                  path: %{endpoint: 1, cluster: 6, attribute: 0},
                  value: true
                }}
             ] = report.attribute_reports
    end

    test "check_subscriptions sends a report on max_interval when nothing changed",
         %{handler: handler, comm_session: comm_session} do
      {_priming_msg, comm_session, handler} =
        subscribe_and_complete(comm_session, handler,
          attribute_paths: [%{endpoint: 1, cluster: 6, attribute: 0}],
          min_interval: 0,
          max_interval: 60
        )

      # Nothing changed and the keep-alive is not yet due → no report.
      {actions, handler} = MessageHandler.check_subscriptions(handler)
      assert Enum.filter(actions, &match?({:send, _, _}, &1)) == []

      # Simulate max_interval elapsing since the priming report, with no change.
      handler = backdate_last_sent(handler, 1, 1, 61)

      {actions, _handler} = MessageHandler.check_subscriptions(handler)
      [{:send, _sid, report_frame}] = Enum.filter(actions, &match?({:send, _, _}, &1))
      {:ok, msg, _cs} = SecureChannel.open(comm_session, report_frame)
      assert msg.proto.opcode == ProtocolID.opcode(:interaction_model, :report_data)

      {:ok, report} = IM.decode(:report_data, msg.proto.payload)
      assert report.subscription_id == 1
      # An unchanged max_interval report carries no changed attributes.
      assert report.attribute_reports == []
    end

    test "report_targets reports only subscriptions covering a changed cluster",
         %{handler: handler, comm_session: comm_session} do
      # Complete phase 2: the priming report is a Report transaction and holds the
      # serialization guard until acknowledged, so a subscription stopped after
      # phase 1 can't report at all — the same correction as 34f7124.
      {_priming_msg, comm_session, handler} =
        subscribe_and_complete(comm_session, handler,
          attribute_paths: [%{endpoint: 1, cluster: 6, attribute: 0}],
          min_interval: 0,
          max_interval: 60
        )

      on_off_name = TestLight.__process_name__(1, :on_off)
      :ok = GenServer.call(on_off_name, {:write_attribute, :on_off, true})

      # A change to a cluster the subscription does not cover → nothing.
      {actions, handler} = MessageHandler.report_targets(handler, [{1, 0x001D}])
      assert Enum.filter(actions, &match?({:send, _, _}, &1)) == []

      # A change to the subscribed cluster → an immediate report of the new value.
      {actions, _handler} = MessageHandler.report_targets(handler, [{1, 6}])
      [{:send, _sid, report_frame}] = Enum.filter(actions, &match?({:send, _, _}, &1))
      {:ok, msg, _cs} = SecureChannel.open(comm_session, report_frame)

      {:ok, report} = IM.decode(:report_data, msg.proto.payload)

      assert [{:data, %{path: %{endpoint: 1, cluster: 6, attribute: 0}, value: true}}] =
               report.attribute_reports
    end

    test "chunked wildcard subscription completes with SubscribeResponse",
         %{handler: handler, comm_session: comm_session} do
      sub_req =
        IM.encode(%IM.SubscribeRequest{
          attribute_paths: [%{}],
          min_interval: 0,
          max_interval: 60
        })

      proto = %ProtoHeader{
        initiator: true,
        needs_ack: true,
        opcode: ProtocolID.opcode(:interaction_model, :subscribe_request),
        exchange_id: 1,
        protocol_id: ProtocolID.protocol_id(:interaction_model),
        payload: sub_req
      }

      {frame, comm_session} = SecureChannel.seal(comm_session, proto)
      {actions, handler} = MessageHandler.handle_frame(handler, frame)

      [{:send, priming_frame}] = Enum.filter(actions, &match?({:send, _}, &1))
      {:ok, priming_msg, comm_session} = SecureChannel.open(comm_session, priming_frame)

      assert ProtocolID.opcode_name(priming_msg.proto.protocol_id, priming_msg.proto.opcode) ==
               :report_data

      {sub_resp, _comm_session, handler} =
        ack_until_subscribe_response(comm_session, handler, priming_msg, 1)

      assert sub_resp.subscription_id == 1
      assert sub_resp.max_interval == 60

      entry = handler.sessions[1]
      refute Map.has_key?(entry.exchange_mgr.pending_subscribe_responses, 1)
      refute Map.has_key?(entry.exchange_mgr.pending_chunks, 1)
    end
  end

  # ── suppress_response (Phase 26) ────────────────────────────────

  describe "suppress_response handling" do
    setup do
      start_supervised!(TestLight)

      handler = new_handler(device: TestLight)
      {comm_session, handler} = run_pase_handshake(handler)
      %{handler: handler, comm_session: comm_session}
    end

    test "WriteRequest with suppress_response skips WriteResponse, sends ACK",
         %{handler: handler, comm_session: comm_session} do
      write_req =
        IM.encode(%IM.WriteRequest{
          suppress_response: true,
          write_requests: [
            %{path: %{endpoint: 1, cluster: 6, attribute: 0}, value: {:bool, true}, version: 0}
          ]
        })

      proto = %ProtoHeader{
        initiator: true,
        needs_ack: true,
        opcode: ProtocolID.opcode(:interaction_model, :write_request),
        exchange_id: 1,
        protocol_id: ProtocolID.protocol_id(:interaction_model),
        payload: write_req
      }

      {frame, comm_session} = SecureChannel.seal(comm_session, proto)
      {actions, _handler} = MessageHandler.handle_frame(handler, frame)

      # Should get a standalone ACK, not a WriteResponse
      send_actions = Enum.filter(actions, &match?({:send, _}, &1))
      assert length(send_actions) == 1

      [{:send, ack_frame}] = send_actions
      {:ok, msg, _comm_session} = SecureChannel.open(comm_session, ack_frame)

      # Verify it's a standalone ACK (secure_channel protocol), not a WriteResponse
      assert msg.proto.opcode == ProtocolID.opcode(:secure_channel, :standalone_ack)
      assert msg.proto.protocol_id == ProtocolID.protocol_id(:secure_channel)
    end

    test "InvokeRequest with suppress_response skips InvokeResponse, sends ACK",
         %{handler: handler, comm_session: comm_session} do
      invoke_req =
        IM.encode(%IM.InvokeRequest{
          suppress_response: true,
          invoke_requests: [
            %{path: %{endpoint: 1, cluster: 6, command: 1}, fields: nil}
          ]
        })

      proto = %ProtoHeader{
        initiator: true,
        needs_ack: true,
        opcode: ProtocolID.opcode(:interaction_model, :invoke_request),
        exchange_id: 2,
        protocol_id: ProtocolID.protocol_id(:interaction_model),
        payload: invoke_req
      }

      {frame, comm_session} = SecureChannel.seal(comm_session, proto)
      {actions, _handler} = MessageHandler.handle_frame(handler, frame)

      send_actions = Enum.filter(actions, &match?({:send, _}, &1))
      assert length(send_actions) == 1

      [{:send, ack_frame}] = send_actions
      {:ok, msg, _comm_session} = SecureChannel.open(comm_session, ack_frame)

      assert msg.proto.opcode == ProtocolID.opcode(:secure_channel, :standalone_ack)
    end

    test "InvokeRequest with suppress_response still executes the command",
         %{handler: handler, comm_session: comm_session} do
      # Invoke "on" command with suppress_response
      invoke_req =
        IM.encode(%IM.InvokeRequest{
          suppress_response: true,
          invoke_requests: [
            %{path: %{endpoint: 1, cluster: 6, command: 1}, fields: nil}
          ]
        })

      proto = %ProtoHeader{
        initiator: true,
        needs_ack: true,
        opcode: ProtocolID.opcode(:interaction_model, :invoke_request),
        exchange_id: 1,
        protocol_id: ProtocolID.protocol_id(:interaction_model),
        payload: invoke_req
      }

      {frame, comm_session} = SecureChannel.seal(comm_session, proto)
      {_actions, handler} = MessageHandler.handle_frame(handler, frame)

      # Read the attribute to verify the command was executed
      read_req =
        IM.encode(%IM.ReadRequest{
          attribute_paths: [%{endpoint: 1, cluster: 6, attribute: 0}]
        })

      proto2 = %ProtoHeader{
        initiator: true,
        needs_ack: true,
        opcode: ProtocolID.opcode(:interaction_model, :read_request),
        exchange_id: 2,
        protocol_id: ProtocolID.protocol_id(:interaction_model),
        payload: read_req
      }

      {frame2, comm_session} = SecureChannel.seal(comm_session, proto2)
      {actions, _handler} = MessageHandler.handle_frame(handler, frame2)

      [{:send, resp_frame} | _] = actions
      {:ok, msg, _comm_session} = SecureChannel.open(comm_session, resp_frame)
      {:ok, report} = IM.decode(:report_data, msg.proto.payload)

      [{:data, data}] = report.attribute_reports
      assert data.value == true
    end

    test "WriteRequest without suppress_response still sends WriteResponse",
         %{handler: handler, comm_session: comm_session} do
      write_req =
        IM.encode(%IM.WriteRequest{
          suppress_response: false,
          write_requests: [
            %{path: %{endpoint: 1, cluster: 6, attribute: 0}, value: {:bool, true}, version: 0}
          ]
        })

      proto = %ProtoHeader{
        initiator: true,
        needs_ack: true,
        opcode: ProtocolID.opcode(:interaction_model, :write_request),
        exchange_id: 1,
        protocol_id: ProtocolID.protocol_id(:interaction_model),
        payload: write_req
      }

      {frame, comm_session} = SecureChannel.seal(comm_session, proto)
      {actions, _handler} = MessageHandler.handle_frame(handler, frame)

      send_actions = Enum.filter(actions, &match?({:send, _}, &1))
      assert length(send_actions) == 1

      [{:send, resp_frame}] = send_actions
      {:ok, msg, _comm_session} = SecureChannel.open(comm_session, resp_frame)

      # Should be a WriteResponse, not a standalone ACK
      assert msg.proto.opcode == ProtocolID.opcode(:interaction_model, :write_response)
    end
  end

  # ── Subscription lifecycle (Phase 25) ───────────────────────────

  describe "subscription lifecycle" do
    setup do
      start_supervised!(TestLight)

      handler = new_handler(device: TestLight)
      {comm_session, handler} = run_pase_handshake(handler)
      %{handler: handler, comm_session: comm_session}
    end

    test "min_interval throttle suppresses early reports",
         %{handler: handler, comm_session: comm_session} do
      # min_interval=60s: a change within 60s of the last send is throttled.
      {_priming_msg, _comm_session, handler} =
        subscribe_and_complete(comm_session, handler,
          attribute_paths: [%{endpoint: 1, cluster: 6, attribute: 0}],
          min_interval: 60,
          max_interval: 120
        )

      # First check after priming — no duplicate report for already-sent values.
      handler = force_due(handler, 1, 1)
      {actions1, handler} = MessageHandler.check_subscriptions(handler)
      assert Enum.filter(actions1, &match?({:send, _, _}, &1)) == []

      # Toggle the light so values change
      on_off_name = TestLight.__process_name__(1, :on_off)
      GenServer.call(on_off_name, {:write_attribute, :on_off, true})

      # Second check — value changed BUT min_interval (60s) has not elapsed since
      # the last send, so the report is throttled.
      handler = force_due(handler, 1, 1)
      {actions2, _handler} = MessageHandler.check_subscriptions(handler)
      assert Enum.filter(actions2, &match?({:send, _, _}, &1)) == []
    end

    test "min_interval=0 allows immediate reports",
         %{handler: handler, comm_session: comm_session} do
      {_priming_msg, _comm_session, handler} =
        subscribe_and_complete(comm_session, handler,
          attribute_paths: [%{endpoint: 1, cluster: 6, attribute: 0}],
          min_interval: 0,
          max_interval: 60
        )

      # First check after priming — no duplicate report for already-sent values.
      handler = force_due(handler, 1, 1)
      {actions1, handler} = MessageHandler.check_subscriptions(handler)
      assert Enum.filter(actions1, &match?({:send, _, _}, &1)) == []

      # Toggle value
      on_off_name = TestLight.__process_name__(1, :on_off)
      GenServer.call(on_off_name, {:write_attribute, :on_off, true})

      # Second report — min_interval=0 means no throttle
      handler = force_due(handler, 1, 1)
      {actions2, _handler} = MessageHandler.check_subscriptions(handler)
      assert length(Enum.filter(actions2, &match?({:send, _, _}, &1))) == 1
    end

    test "close_session removes session and subscriptions",
         %{handler: handler, comm_session: comm_session} do
      # Subscribe
      sub_req =
        IM.encode(%IM.SubscribeRequest{
          attribute_paths: [%{endpoint: 1, cluster: 6, attribute: 0}],
          min_interval: 0,
          max_interval: 60
        })

      proto = %ProtoHeader{
        initiator: true,
        needs_ack: true,
        opcode: ProtocolID.opcode(:interaction_model, :subscribe_request),
        exchange_id: 1,
        protocol_id: ProtocolID.protocol_id(:interaction_model),
        payload: sub_req
      }

      {frame, _comm_session} = SecureChannel.seal(comm_session, proto)
      {_actions, handler} = MessageHandler.handle_frame(handler, frame)

      # Verify session exists with active subscription
      assert Map.has_key?(handler.sessions, 1)
      assert MatterEx.IM.SubscriptionManager.active?(handler.sessions[1].subscription_mgr)

      # Close session
      {actions, handler} = MessageHandler.close_session(handler, 1)
      assert [{:session_closed, 1}] = actions
      refute Map.has_key?(handler.sessions, 1)

      # check_subscriptions produces nothing (no sessions)
      {actions, _handler} = MessageHandler.check_subscriptions(handler)
      assert actions == []
    end

    test "close_session for non-existent session is no-op", %{handler: handler} do
      {actions, _handler} = MessageHandler.close_session(handler, 999)
      assert actions == []
    end
  end

  # ── Session management ──────────────────────────────────────────

  describe "session management" do
    test "unknown session_id returns error" do
      handler = new_handler()

      # Build a fake encrypted frame with session_id=99
      header = %Header{
        session_id: 99,
        message_counter: 0,
        privacy: true,
        session_type: :unicast
      }

      # Just the header bytes — will fail at session lookup before decrypt
      frame = IO.iodata_to_binary(Header.encode(header)) <> <<0::128>>

      {actions, _handler} = MessageHandler.handle_frame(handler, frame)
      assert [{:error, :unknown_session}] = actions
    end

    test "session stored after PASE has correct IDs" do
      handler = new_handler()
      {_comm_session, handler} = run_pase_handshake(handler)

      entry = handler.sessions[1]
      assert entry.session.local_session_id == 1
      assert entry.session.peer_session_id == 2
    end

    test "reset_operational drops CASE, sessions, and group keys but keeps PASE" do
      handler = new_handler(device: TestLight)
      {_comm_session, handler} = run_pase_handshake(handler)

      {pub, priv} = MatterEx.Crypto.Certificate.generate_keypair()
      noc = MatterEx.CASE.Messages.encode_noc(1, 1, pub)

      handler =
        MessageHandler.update_case(handler,
          noc: noc,
          private_key: priv,
          ipk: :crypto.strong_rand_bytes(16),
          node_id: 1,
          fabric_id: 1,
          fabric_index: 1
        )

      handler =
        MessageHandler.update_group_keys(handler, [
          %{group_id: 1, session_id: 0xFF01, encrypt_key: :crypto.strong_rand_bytes(16)}
        ])

      assert map_size(handler.sessions) > 0
      assert map_size(handler.case_states) > 0
      assert map_size(handler.group_keys) > 0

      reset = MessageHandler.reset_operational(handler)

      assert reset.case_states == %{}
      assert reset.sessions == %{}
      assert reset.group_keys == %{}
      # PASE responder + device preserved so the node can be re-commissioned.
      assert reset.pase == handler.pase
      assert reset.device == TestLight
      assert reset.max_interval_cap == handler.max_interval_cap
    end
  end

  # ── MRP timer handling ─────────────────────────────────────────

  describe "MRP timer handling" do
    setup do
      start_supervised!(TestLight)

      handler = new_handler(device: TestLight)
      {comm_session, handler} = run_pase_handshake(handler)
      %{handler: handler, comm_session: comm_session}
    end

    test "schedule_mrp action returned for IM response", %{
      handler: handler,
      comm_session: comm_session
    } do
      read_req =
        IM.encode(%IM.ReadRequest{
          attribute_paths: [%{endpoint: 1, cluster: 6, attribute: 0}]
        })

      proto = %ProtoHeader{
        initiator: true,
        needs_ack: true,
        opcode: ProtocolID.opcode(:interaction_model, :read_request),
        exchange_id: 1,
        protocol_id: ProtocolID.protocol_id(:interaction_model),
        payload: read_req
      }

      {frame, _comm_session} = SecureChannel.seal(comm_session, proto)
      {actions, handler} = MessageHandler.handle_frame(handler, frame)

      mrp_actions = Enum.filter(actions, &match?({:schedule_mrp, _, _, _, _}, &1))
      assert [{:schedule_mrp, 1, pending_id, 0, timeout}] = mrp_actions
      assert timeout > 0
      assert Map.has_key?(handler.sessions[1].exchange_mgr.mrp.pending, pending_id)
      assert handler.sessions[1].exchange_mgr.mrp.pending[pending_id].exchange_id == 1
    end

    test "handle_mrp_timeout for unknown session returns nil", %{handler: handler} do
      {action, _handler} = MessageHandler.handle_mrp_timeout(handler, 999, 1, 0)
      assert action == nil
    end
  end

  # ── CASE via MessageHandler ────────────────────────────────────

  describe "CASE via MessageHandler" do
    setup do
      start_supervised!(TestLight)
      :ok
    end

    # Returns the handler and what an initiator in the same fabric needs.
    defp new_handler_with_case(opts) do
      device = Keyword.get(opts, :device)

      fabric = TestFabric.new(1)
      {noc, priv} = TestFabric.noc(fabric, 1)
      epoch_key = Keyword.get(opts, :ipk, :crypto.strong_rand_bytes(16))

      handler =
        MessageHandler.new(
          device: device,
          passcode: @passcode,
          salt: @salt,
          iterations: @iterations,
          local_session_id: 1,
          noc: noc,
          private_key: priv,
          ipk: epoch_key,
          root_cert: fabric.rcac,
          node_id: 1,
          fabric_id: 1
        )

      {handler, %{fabric: fabric, ipk: TestFabric.operational_ipk(fabric, epoch_key)}}
    end

    defp new_case_initiator(%{fabric: fabric, ipk: ipk}) do
      {noc, priv} = TestFabric.noc(fabric, 2)

      MatterEx.CASE.new_initiator(
        noc: noc,
        private_key: priv,
        ipk: ipk,
        root_public_key: fabric.root_public_key,
        node_id: 2,
        fabric_id: 1,
        local_session_id: 100,
        peer_node_id: 1,
        peer_fabric_id: 1
      )
    end

    defp build_case_frame(opcode_name, payload, exchange_id, counter) do
      header = %Header{
        session_id: 0,
        message_counter: counter,
        privacy: false,
        session_type: :unicast
      }

      opcode_num = ProtocolID.opcode(:secure_channel, opcode_name)

      proto = %ProtoHeader{
        initiator: true,
        opcode: opcode_num,
        exchange_id: exchange_id,
        protocol_id: 0x0000,
        payload: payload
      }

      IO.iodata_to_binary(MessageCodec.encode(header, proto))
    end

    defp run_case_handshake(handler, peer) do
      init = new_case_initiator(peer)
      exchange_id = 10

      # Step 1: Initiator sends Sigma1
      {:send, :case_sigma1, sigma1_payload, init} = MatterEx.CASE.initiate(init)
      frame = build_case_frame(:case_sigma1, sigma1_payload, exchange_id, 0)
      {actions, handler} = MessageHandler.handle_frame(handler, frame)
      [{:send, sigma2_frame}] = actions

      # Step 2: Initiator processes Sigma2
      {:ok, sigma2_msg} = MessageCodec.decode(sigma2_frame)

      {:send, :case_sigma3, sigma3_payload, init} =
        MatterEx.CASE.handle(init, :case_sigma2, sigma2_msg.proto.payload)

      # Step 3: Initiator sends Sigma3
      frame = build_case_frame(:case_sigma3, sigma3_payload, exchange_id, 1)
      {actions, handler} = MessageHandler.handle_frame(handler, frame)

      [{:send, sr_frame} | lifecycle_actions] = actions
      {:session_established, session_id} = List.last(lifecycle_actions)
      assert session_id > 0

      # Step 4: Initiator processes StatusReport
      {:ok, sr_msg} = MessageCodec.decode(sr_frame)

      {:established, init_session, _init} =
        MatterEx.CASE.handle(init, :status_report, sr_msg.proto.payload)

      {init_session, handler, session_id}
    end

    test "Sigma1 → Sigma2 response via MessageHandler" do
      {handler, peer} = new_handler_with_case(device: TestLight)
      init = new_case_initiator(peer)

      {:send, :case_sigma1, sigma1_payload, _init} = MatterEx.CASE.initiate(init)
      frame = build_case_frame(:case_sigma1, sigma1_payload, 10, 0)

      {actions, handler} = MessageHandler.handle_frame(handler, frame)
      assert [{:send, sigma2_frame}] = actions

      {:ok, msg} = MessageCodec.decode(sigma2_frame)
      assert msg.proto.opcode == ProtocolID.opcode(:secure_channel, :case_sigma2)
      assert msg.proto.initiator == false

      # CASE state advanced (fabric_index 1)
      assert handler.case_states[1].state == :sigma2_sent
    end

    test "full CASE handshake through MessageHandler → session established" do
      {handler, peer} = new_handler_with_case(device: TestLight)
      {_init_session, handler, session_id} = run_case_handshake(handler, peer)

      assert Map.has_key?(handler.sessions, session_id)
      entry = handler.sessions[session_id]
      assert entry.session.local_session_id == session_id
    end

    test "new CASE session replaces old session from same fabric peer" do
      {handler, peer} = new_handler_with_case(device: TestLight)

      {_init_session1, handler, session_id1} = run_case_handshake(handler, peer)
      assert Map.has_key?(handler.sessions, session_id1)

      {_init_session2, handler, session_id2} = run_case_handshake(handler, peer)

      refute Map.has_key?(handler.sessions, session_id1)
      assert Map.has_key?(handler.sessions, session_id2)

      case_sessions =
        Enum.filter(handler.sessions, fn {_sid, entry} ->
          entry.session.auth_mode == :case and entry.session.fabric_index == 1 and
            entry.session.peer_node_id == 2
        end)

      assert length(case_sessions) == 1
    end

    test "encrypted IM after CASE session with ACL" do
      {handler, peer} = new_handler_with_case(device: TestLight)
      {init_session, handler, _session_id} = run_case_handshake(handler, peer)

      # Seed admin ACL entry for the CASE initiator (node_id=2, fabric=1)
      seed_acl(TestLight, 2)

      # Read on_off via CASE-established session
      read_req =
        IM.encode(%IM.ReadRequest{
          attribute_paths: [%{endpoint: 1, cluster: 6, attribute: 0}]
        })

      proto = %ProtoHeader{
        initiator: true,
        needs_ack: true,
        opcode: ProtocolID.opcode(:interaction_model, :read_request),
        exchange_id: 1,
        protocol_id: ProtocolID.protocol_id(:interaction_model),
        payload: read_req
      }

      {frame, init_session} = SecureChannel.seal(init_session, proto)
      {actions, _handler} = MessageHandler.handle_frame(handler, frame)

      send_actions = Enum.filter(actions, &match?({:send, _}, &1))
      assert length(send_actions) == 1

      [{:send, resp_frame}] = send_actions
      {:ok, msg, _init_session} = SecureChannel.open(init_session, resp_frame)
      assert msg.proto.opcode == ProtocolID.opcode(:interaction_model, :report_data)

      {:ok, report} = IM.decode(:report_data, msg.proto.payload)
      assert [{:data, _data}] = report.attribute_reports
    end

    test "PASE and CASE can coexist" do
      {handler, peer} = new_handler_with_case(device: TestLight)

      # First: PASE handshake
      {_pase_session, handler} = run_pase_handshake(handler)
      assert Map.has_key?(handler.sessions, 1)

      # Then: CASE handshake
      {_init_session, handler, case_session_id} = run_case_handshake(handler, peer)
      assert Map.has_key?(handler.sessions, case_session_id)

      # Both sessions exist
      assert map_size(handler.sessions) == 2
    end

    test "case_sigma2_resume routed to CASE handler, not PASE" do
      {handler, _peer} = new_handler_with_case(device: TestLight)

      # Send a case_sigma2_resume opcode — should go to CASE handler (error),
      # not crash in PASE
      frame = build_case_frame(:case_sigma2_resume, <<>>, 99, 0)
      {actions, _handler} = MessageHandler.handle_frame(handler, frame)

      assert [{:error, :unexpected_message}] = actions
    end

    test "multi-fabric: two fabrics can each accept CASE" do
      # Create handler with fabric 1
      fabric1 = TestFabric.new(1)
      {noc1, priv1} = TestFabric.noc(fabric1, 1)
      ipk1 = :crypto.strong_rand_bytes(16)

      handler =
        MessageHandler.new(
          device: TestLight,
          passcode: @passcode,
          salt: @salt,
          iterations: @iterations,
          local_session_id: 1,
          noc: noc1,
          private_key: priv1,
          ipk: ipk1,
          root_cert: fabric1.rcac,
          node_id: 1,
          fabric_id: 1,
          fabric_index: 1
        )

      # Add fabric 2
      fabric2 = TestFabric.new(2)
      {noc2, priv2} = TestFabric.noc(fabric2, 10)
      ipk2 = :crypto.strong_rand_bytes(16)

      handler =
        MessageHandler.update_case(handler,
          noc: noc2,
          private_key: priv2,
          ipk: ipk2,
          root_cert: fabric2.rcac,
          node_id: 10,
          fabric_id: 2,
          fabric_index: 2
        )

      assert map_size(handler.case_states) == 2

      # Initiator for fabric 1
      {init_noc1, init_priv1} = TestFabric.noc(fabric1, 2)

      init1 =
        MatterEx.CASE.new_initiator(
          noc: init_noc1,
          private_key: init_priv1,
          ipk: TestFabric.operational_ipk(fabric1, ipk1),
          root_public_key: fabric1.root_public_key,
          node_id: 2,
          fabric_id: 1,
          local_session_id: 100,
          peer_node_id: 1,
          peer_fabric_id: 1
        )

      # Run CASE handshake for fabric 1
      {:send, :case_sigma1, sigma1, init1} = MatterEx.CASE.initiate(init1)
      frame = build_case_frame(:case_sigma1, sigma1, 10, 0)
      {[{:send, sigma2_frame}], handler} = MessageHandler.handle_frame(handler, frame)

      {:ok, sigma2_msg} = MessageCodec.decode(sigma2_frame)

      {:send, :case_sigma3, sigma3, _init1} =
        MatterEx.CASE.handle(init1, :case_sigma2, sigma2_msg.proto.payload)

      frame = build_case_frame(:case_sigma3, sigma3, 10, 1)
      {actions, handler} = MessageHandler.handle_frame(handler, frame)
      [{:send, _sr}, {:session_established, sid1}] = actions
      assert Map.has_key?(handler.sessions, sid1)

      # Initiator for fabric 2
      {init_noc2, init_priv2} = TestFabric.noc(fabric2, 20)

      init2 =
        MatterEx.CASE.new_initiator(
          noc: init_noc2,
          private_key: init_priv2,
          ipk: TestFabric.operational_ipk(fabric2, ipk2),
          root_public_key: fabric2.root_public_key,
          node_id: 20,
          fabric_id: 2,
          local_session_id: 200,
          peer_node_id: 10,
          peer_fabric_id: 2
        )

      # Run CASE handshake for fabric 2
      {:send, :case_sigma1, sigma1_2, init2} = MatterEx.CASE.initiate(init2)
      frame = build_case_frame(:case_sigma1, sigma1_2, 20, 2)
      {[{:send, sigma2_frame2}], handler} = MessageHandler.handle_frame(handler, frame)

      {:ok, sigma2_msg2} = MessageCodec.decode(sigma2_frame2)

      {:send, :case_sigma3, sigma3_2, _init2} =
        MatterEx.CASE.handle(init2, :case_sigma2, sigma2_msg2.proto.payload)

      frame = build_case_frame(:case_sigma3, sigma3_2, 20, 3)
      {actions2, handler} = MessageHandler.handle_frame(handler, frame)
      [{:send, _sr2}, {:session_established, sid2}] = actions2
      assert Map.has_key?(handler.sessions, sid2)

      # Both sessions exist with different IDs
      assert sid1 != sid2
      assert map_size(handler.sessions) >= 2
    end
  end

  # ── Commissioning flow ──────────────────────────────────────────

  describe "commissioning flow" do
    setup do
      start_supervised!(TestLight)
      start_supervised!({MatterEx.Commissioning, name: MatterEx.Commissioning})
      :ok
    end

    defp send_invoke(handler, session, endpoint, cluster_id, command_id, fields) do
      invoke_req =
        IM.encode(%IM.InvokeRequest{
          invoke_requests: [
            %{
              path: %{endpoint: endpoint, cluster: cluster_id, command: command_id},
              fields: fields
            }
          ]
        })

      proto = %ProtoHeader{
        initiator: true,
        needs_ack: true,
        opcode: ProtocolID.opcode(:interaction_model, :invoke_request),
        exchange_id: :rand.uniform(65534),
        protocol_id: ProtocolID.protocol_id(:interaction_model),
        payload: invoke_req
      }

      {frame, session} = SecureChannel.seal(session, proto)
      {actions, handler} = MessageHandler.handle_frame(handler, frame)

      send_actions = Enum.filter(actions, &match?({:send, _}, &1))
      [{:send, resp_frame}] = send_actions

      {:ok, msg, session} = SecureChannel.open(session, resp_frame)
      {:ok, response} = IM.decode(:invoke_response, msg.proto.payload)

      {response, session, handler}
    end

    test "full PASE → commission → CASE credentials available" do
      handler = new_handler(device: TestLight)
      {comm_session, handler} = run_pase_handshake(handler)

      # 1. ArmFailSafe (endpoint 0, cluster 0x0030, command 0x00)
      {response, comm_session, handler} =
        send_invoke(handler, comm_session, 0, 0x0030, 0x00, %{0 => {:uint, 900}, 1 => {:uint, 1}})

      [{:command, arm_resp}] = response.invoke_responses
      # ErrorCode=OK
      assert arm_resp.fields[0] == 0

      # 2. CSRRequest (endpoint 0, cluster 0x003E, command 0x04)
      csr_nonce = :crypto.strong_rand_bytes(32)

      {response, comm_session, handler} =
        send_invoke(handler, comm_session, 0, 0x003E, 0x04, %{0 => {:bytes, csr_nonce}})

      [{:command, cmd_data}] = response.invoke_responses
      nocsr_elements = cmd_data.fields[0]

      # Decode NOCSR to get the public key from the PKCS#10 CSR
      nocsr_decoded = MatterEx.TLV.decode(nocsr_elements)
      pub_key = MatterEx.Crypto.Certificate.pubkey_from_csr(nocsr_decoded[1])

      # 3. AddTrustedRootCert (endpoint 0, cluster 0x003E, command 0x0B)
      root_cert = :crypto.strong_rand_bytes(200)

      {_response, comm_session, handler} =
        send_invoke(handler, comm_session, 0, 0x003E, 0x0B, %{0 => {:bytes, root_cert}})

      # 4. AddNOC (endpoint 0, cluster 0x003E, command 0x06)
      noc = MatterEx.CASE.Messages.encode_noc(42, 1, pub_key)
      ipk = :crypto.strong_rand_bytes(16)

      {response, comm_session, handler} =
        send_invoke(handler, comm_session, 0, 0x003E, 0x06, %{
          0 => {:bytes, noc},
          2 => {:bytes, ipk},
          3 => {:uint, 112_233},
          4 => {:uint, 0xFFF1}
        })

      [{:command, noc_resp}] = response.invoke_responses
      # StatusCode=Success
      assert noc_resp.fields[0] == 0

      # 5. CommissioningComplete (endpoint 0, cluster 0x0030, command 0x04)
      {response, _comm_session, handler} =
        send_invoke(handler, comm_session, 0, 0x0030, 0x04, nil)

      [{:command, cc_resp}] = response.invoke_responses
      # Success
      assert cc_resp.fields[0] == 0

      # Commissioning Agent should now have credentials
      assert MatterEx.Commissioning.commissioned?()
      creds = MatterEx.Commissioning.get_credentials()
      assert creds.node_id == 42
      assert creds.fabric_id == 1

      # Update handler with CASE credentials
      handler = MessageHandler.update_case(handler, Keyword.new(creds))
      assert map_size(handler.case_states) > 0
      assert handler.case_states[1].node_id == 42
    end

    test "commissioned credentials produce valid CASE session" do
      handler = new_handler(device: TestLight)
      {comm_session, handler} = run_pase_handshake(handler)

      # Quick commission: CSRRequest → AddRoot → AddNOC → CommissioningComplete
      {_response, comm_session, handler} =
        send_invoke(handler, comm_session, 0, 0x0030, 0x00, %{0 => {:uint, 900}, 1 => {:uint, 0}})

      csr_nonce = :crypto.strong_rand_bytes(32)

      {response, comm_session, handler} =
        send_invoke(handler, comm_session, 0, 0x003E, 0x04, %{0 => {:bytes, csr_nonce}})

      [{:command, cmd_data}] = response.invoke_responses
      nocsr_decoded = MatterEx.TLV.decode(cmd_data.fields[0])
      pub_key = MatterEx.Crypto.Certificate.pubkey_from_csr(nocsr_decoded[1])

      fabric = TestFabric.new(1)

      {_response, comm_session, handler} =
        send_invoke(handler, comm_session, 0, 0x003E, 0x0B, %{0 => {:bytes, fabric.rcac}})

      ipk = :crypto.strong_rand_bytes(16)
      {noc, nil} = TestFabric.noc(fabric, 42, public_key: pub_key)

      {_response, comm_session, handler} =
        send_invoke(handler, comm_session, 0, 0x003E, 0x06, %{
          0 => {:bytes, noc},
          2 => {:bytes, ipk},
          3 => {:uint, 112_233},
          4 => {:uint, 0xFFF1}
        })

      {_response, _comm_session, handler} =
        send_invoke(handler, comm_session, 0, 0x0030, 0x04, nil)

      # Update CASE from commissioning credentials
      creds = MatterEx.Commissioning.get_credentials()
      handler = MessageHandler.update_case(handler, Keyword.new(creds))

      # Now do a CASE handshake with the commissioned credentials
      {init_noc, init_priv} = TestFabric.noc(fabric, 2)

      init =
        MatterEx.CASE.new_initiator(
          noc: init_noc,
          private_key: init_priv,
          ipk: TestFabric.operational_ipk(fabric, ipk),
          root_public_key: fabric.root_public_key,
          node_id: 2,
          fabric_id: 1,
          local_session_id: 200,
          peer_node_id: 42,
          peer_fabric_id: 1
        )

      # Sigma1
      {:send, :case_sigma1, sigma1_payload, init} = MatterEx.CASE.initiate(init)
      frame = build_pase_frame(:case_sigma1, sigma1_payload, 50, counter: 100)
      {actions, handler} = MessageHandler.handle_frame(handler, frame)
      [{:send, sigma2_frame}] = actions

      # Sigma2 → Sigma3
      {:ok, sigma2_msg} = MessageCodec.decode(sigma2_frame)

      {:send, :case_sigma3, sigma3_payload, _init} =
        MatterEx.CASE.handle(init, :case_sigma2, sigma2_msg.proto.payload)

      frame = build_pase_frame(:case_sigma3, sigma3_payload, 50, counter: 101)
      {actions, handler} = MessageHandler.handle_frame(handler, frame)

      [{:send, _sr_frame}, {:session_established, case_session_id}] = actions
      assert Map.has_key?(handler.sessions, case_session_id)

      # Verify the session node_id matches commissioned id
      session = handler.sessions[case_session_id].session
      assert session.local_node_id == 42
    end

    test "successful remove_fabric clears CASE subscriptions for that fabric" do
      handler = new_handler(device: TestLight)
      {comm_session, handler} = run_pase_handshake(handler)

      {_response, comm_session, handler} =
        send_invoke(handler, comm_session, 0, 0x0030, 0x00, %{0 => {:uint, 900}, 1 => {:uint, 0}})

      {response, comm_session, handler} =
        send_invoke(handler, comm_session, 0, 0x003E, 0x04, %{
          0 => {:bytes, :crypto.strong_rand_bytes(32)}
        })

      fabric = TestFabric.new(1)
      [{:command, cmd_data}] = response.invoke_responses
      nocsr_decoded = MatterEx.TLV.decode(cmd_data.fields[0])
      pub_key = MatterEx.Crypto.Certificate.pubkey_from_csr(nocsr_decoded[1])

      {_response, comm_session, handler} =
        send_invoke(handler, comm_session, 0, 0x003E, 0x0B, %{0 => {:bytes, fabric.rcac}})

      ipk = :crypto.strong_rand_bytes(16)
      {noc, nil} = TestFabric.noc(fabric, 42, public_key: pub_key)

      {_response, comm_session, handler} =
        send_invoke(handler, comm_session, 0, 0x003E, 0x06, %{
          0 => {:bytes, noc},
          2 => {:bytes, ipk},
          3 => {:uint, 112_233},
          4 => {:uint, 0xFFF1}
        })

      {_response, _comm_session, handler} =
        send_invoke(handler, comm_session, 0, 0x0030, 0x04, nil)

      creds = MatterEx.Commissioning.get_credentials()
      handler = MessageHandler.update_case(handler, Keyword.new(creds))

      {init_noc, init_priv} = TestFabric.noc(fabric, 2)

      init =
        MatterEx.CASE.new_initiator(
          noc: init_noc,
          private_key: init_priv,
          ipk: TestFabric.operational_ipk(fabric, ipk),
          root_public_key: fabric.root_public_key,
          node_id: 2,
          fabric_id: 1,
          local_session_id: 200,
          peer_node_id: 42,
          peer_fabric_id: 1
        )

      {:send, :case_sigma1, sigma1_payload, init} = MatterEx.CASE.initiate(init)
      frame = build_pase_frame(:case_sigma1, sigma1_payload, 50, counter: 100)
      {[{:send, sigma2_frame}], handler} = MessageHandler.handle_frame(handler, frame)
      {:ok, sigma2_msg} = MessageCodec.decode(sigma2_frame)

      {:send, :case_sigma3, sigma3_payload, init} =
        MatterEx.CASE.handle(init, :case_sigma2, sigma2_msg.proto.payload)

      frame = build_pase_frame(:case_sigma3, sigma3_payload, 50, counter: 101)
      {actions, handler} = MessageHandler.handle_frame(handler, frame)
      [{:send, sr_frame}, {:session_established, case_session_id}] = actions
      {:ok, sr_msg} = MessageCodec.decode(sr_frame)

      {:established, case_session, _init} =
        MatterEx.CASE.handle(init, :status_report, sr_msg.proto.payload)

      seed_acl(TestLight, 2)

      subscribe_req =
        IM.encode(%IM.SubscribeRequest{
          attribute_paths: [%{endpoint: 1, cluster: 6, attribute: 0}],
          min_interval: 0,
          max_interval: 60
        })

      subscribe_proto = %ProtoHeader{
        initiator: true,
        needs_ack: true,
        opcode: ProtocolID.opcode(:interaction_model, :subscribe_request),
        exchange_id: 1,
        protocol_id: ProtocolID.protocol_id(:interaction_model),
        payload: subscribe_req
      }

      {frame, case_session} = SecureChannel.seal(case_session, subscribe_proto)
      {actions, handler} = MessageHandler.handle_frame(handler, frame)
      [{:send, priming_frame} | _] = actions
      {:ok, priming_msg, case_session} = SecureChannel.open(case_session, priming_frame)
      {case_session, handler} = complete_subscribe(case_session, handler, priming_msg, 1)

      assert MatterEx.IM.SubscriptionManager.active?(
               handler.sessions[case_session_id].subscription_mgr
             )

      {_response, _case_session, handler} =
        send_invoke(handler, case_session, 0, 0x003E, 0x0A, %{0 => {:uint, 1}})

      refute MatterEx.IM.SubscriptionManager.active?(
               handler.sessions[case_session_id].subscription_mgr
             )

      {actions, _handler} = MessageHandler.check_subscriptions(handler)
      assert Enum.filter(actions, &match?({:send, _, _}, &1)) == []
    end
  end

  # ── ACL enforcement ─────────────────────────────────────────────

  describe "ACL enforcement" do
    setup do
      start_supervised!(TestLight)
      :ok
    end

    test "PASE session bypasses ACL (empty ACL still allows read)" do
      handler = new_handler(device: TestLight)
      {comm_session, handler} = run_pase_handshake(handler)

      read_req =
        IM.encode(%IM.ReadRequest{
          attribute_paths: [%{endpoint: 1, cluster: 6, attribute: 0}]
        })

      proto = %ProtoHeader{
        initiator: true,
        needs_ack: true,
        opcode: ProtocolID.opcode(:interaction_model, :read_request),
        exchange_id: 1,
        protocol_id: ProtocolID.protocol_id(:interaction_model),
        payload: read_req
      }

      {frame, comm_session} = SecureChannel.seal(comm_session, proto)
      {actions, _handler} = MessageHandler.handle_frame(handler, frame)

      [{:send, resp_frame} | _] = actions
      {:ok, msg, _comm_session} = SecureChannel.open(comm_session, resp_frame)
      {:ok, report} = IM.decode(:report_data, msg.proto.payload)

      # PASE bypasses ACL — should get data, not status error
      assert [{:data, data}] = report.attribute_reports
      assert data.value == false
    end

    test "CASE session denied when no ACL entries" do
      {handler, peer} = new_handler_with_case(device: TestLight)
      {init_session, handler, _session_id} = run_case_handshake(handler, peer)

      # No ACL entries seeded — CASE read should be denied
      read_req =
        IM.encode(%IM.ReadRequest{
          attribute_paths: [%{endpoint: 1, cluster: 6, attribute: 0}]
        })

      proto = %ProtoHeader{
        initiator: true,
        needs_ack: true,
        opcode: ProtocolID.opcode(:interaction_model, :read_request),
        exchange_id: 1,
        protocol_id: ProtocolID.protocol_id(:interaction_model),
        payload: read_req
      }

      {frame, init_session} = SecureChannel.seal(init_session, proto)
      {actions, _handler} = MessageHandler.handle_frame(handler, frame)

      [{:send, resp_frame} | _] = actions
      {:ok, msg, _init_session} = SecureChannel.open(init_session, resp_frame)
      {:ok, report} = IM.decode(:report_data, msg.proto.payload)

      # CASE without ACL → denied (status error, not data)
      assert [{:status, status}] = report.attribute_reports
      assert status.status == MatterEx.IM.Status.status_code(:unsupported_access)
    end

    test "CASE session allowed with admin ACL entry" do
      {handler, peer} = new_handler_with_case(device: TestLight)
      {init_session, handler, _session_id} = run_case_handshake(handler, peer)

      # Seed admin ACL for the CASE initiator (node_id=2)
      seed_acl(TestLight, 2)

      read_req =
        IM.encode(%IM.ReadRequest{
          attribute_paths: [%{endpoint: 1, cluster: 6, attribute: 0}]
        })

      proto = %ProtoHeader{
        initiator: true,
        needs_ack: true,
        opcode: ProtocolID.opcode(:interaction_model, :read_request),
        exchange_id: 1,
        protocol_id: ProtocolID.protocol_id(:interaction_model),
        payload: read_req
      }

      {frame, init_session} = SecureChannel.seal(init_session, proto)
      {actions, _handler} = MessageHandler.handle_frame(handler, frame)

      [{:send, resp_frame} | _] = actions
      {:ok, msg, _init_session} = SecureChannel.open(init_session, resp_frame)
      {:ok, report} = IM.decode(:report_data, msg.proto.payload)

      # Admin ACL → allowed (data, not status error)
      assert [{:data, data}] = report.attribute_reports
      assert data.value == false
    end

    test "CASE session with View privilege can read but not invoke" do
      {handler, peer} = new_handler_with_case(device: TestLight)
      {init_session, handler, _session_id} = run_case_handshake(handler, peer)

      # Seed View-only ACL (privilege=1) for initiator
      seed_acl(TestLight, 2, 1)

      # Read should succeed (requires View)
      read_req =
        IM.encode(%IM.ReadRequest{
          attribute_paths: [%{endpoint: 1, cluster: 6, attribute: 0}]
        })

      proto = %ProtoHeader{
        initiator: true,
        needs_ack: true,
        opcode: ProtocolID.opcode(:interaction_model, :read_request),
        exchange_id: 1,
        protocol_id: ProtocolID.protocol_id(:interaction_model),
        payload: read_req
      }

      {frame, init_session} = SecureChannel.seal(init_session, proto)
      {actions, handler} = MessageHandler.handle_frame(handler, frame)

      [{:send, resp_frame} | _] = actions
      {:ok, msg, init_session} = SecureChannel.open(init_session, resp_frame)
      {:ok, report} = IM.decode(:report_data, msg.proto.payload)
      assert [{:data, _}] = report.attribute_reports

      # Invoke should be denied (requires Operate, we only have View)
      invoke_req =
        IM.encode(%IM.InvokeRequest{
          invoke_requests: [
            %{path: %{endpoint: 1, cluster: 6, command: 1}, fields: nil}
          ]
        })

      proto2 = %ProtoHeader{
        initiator: true,
        needs_ack: true,
        opcode: ProtocolID.opcode(:interaction_model, :invoke_request),
        exchange_id: 2,
        protocol_id: ProtocolID.protocol_id(:interaction_model),
        payload: invoke_req
      }

      {frame2, init_session} = SecureChannel.seal(init_session, proto2)
      {actions2, _handler} = MessageHandler.handle_frame(handler, frame2)

      [{:send, resp_frame2} | _] = actions2
      {:ok, msg2, _init_session} = SecureChannel.open(init_session, resp_frame2)
      {:ok, invoke_resp} = IM.decode(:invoke_response, msg2.proto.payload)

      [{:status, status}] = invoke_resp.invoke_responses
      assert status.status == MatterEx.IM.Status.status_code(:unsupported_access)
    end
  end

  # ── Full end-to-end ─────────────────────────────────────────────

  describe "full end-to-end" do
    setup do
      start_supervised!(TestLight)
      :ok
    end

    test "PASE handshake → read attribute → verify value" do
      handler = new_handler(device: TestLight)
      {comm_session, handler} = run_pase_handshake(handler)

      # Read on_off attribute (should be false by default)
      read_req =
        IM.encode(%IM.ReadRequest{
          attribute_paths: [%{endpoint: 1, cluster: 6, attribute: 0}],
          fabric_filtered: true
        })

      proto = %ProtoHeader{
        initiator: true,
        needs_ack: true,
        opcode: ProtocolID.opcode(:interaction_model, :read_request),
        exchange_id: 1,
        protocol_id: ProtocolID.protocol_id(:interaction_model),
        payload: read_req
      }

      {frame, comm_session} = SecureChannel.seal(comm_session, proto)
      {actions, handler} = MessageHandler.handle_frame(handler, frame)
      [{:send, resp_frame} | _] = actions

      {:ok, msg, comm_session} = SecureChannel.open(comm_session, resp_frame)
      {:ok, report} = IM.decode(:report_data, msg.proto.payload)

      [{:data, data}] = report.attribute_reports
      # default on_off value
      assert data.value == false

      # Invoke "on" command
      invoke_req =
        IM.encode(%IM.InvokeRequest{
          invoke_requests: [
            %{path: %{endpoint: 1, cluster: 6, command: 1}, fields: nil}
          ]
        })

      proto2 = %ProtoHeader{
        initiator: true,
        needs_ack: true,
        opcode: ProtocolID.opcode(:interaction_model, :invoke_request),
        exchange_id: 2,
        protocol_id: ProtocolID.protocol_id(:interaction_model),
        payload: invoke_req
      }

      {frame2, comm_session} = SecureChannel.seal(comm_session, proto2)
      {actions2, handler} = MessageHandler.handle_frame(handler, frame2)
      [{:send, _invoke_resp} | _] = actions2

      # Read again — should now be true
      read_req2 =
        IM.encode(%IM.ReadRequest{
          attribute_paths: [%{endpoint: 1, cluster: 6, attribute: 0}],
          fabric_filtered: true
        })

      proto3 = %ProtoHeader{
        initiator: true,
        needs_ack: true,
        opcode: ProtocolID.opcode(:interaction_model, :read_request),
        exchange_id: 3,
        protocol_id: ProtocolID.protocol_id(:interaction_model),
        payload: read_req2
      }

      {frame3, comm_session} = SecureChannel.seal(comm_session, proto3)
      {actions3, _handler} = MessageHandler.handle_frame(handler, frame3)
      [{:send, resp_frame3} | _] = actions3

      {:ok, msg3, _comm_session} = SecureChannel.open(comm_session, resp_frame3)
      {:ok, report3} = IM.decode(:report_data, msg3.proto.payload)

      [{:data, data3}] = report3.attribute_reports
      # on_off is now true!
      assert data3.value == true
    end
  end

  # ── Group Messaging ──────────────────────────────────────────────

  describe "group messaging" do
    setup do
      start_supervised!(TestLight)
      handler = new_handler(device: TestLight)

      # Create group key entry
      epoch_key = :crypto.strong_rand_bytes(16)
      alias MatterEx.Crypto.GroupKey
      op_key = GroupKey.operational_key(epoch_key)
      enc_key = GroupKey.encryption_key(op_key, 100)
      session_id = GroupKey.session_id(op_key)

      group_entry = %{group_id: 100, session_id: session_id, encrypt_key: enc_key}
      handler = MessageHandler.update_group_keys(handler, [group_entry])

      %{handler: handler, enc_key: enc_key, session_id: session_id, group_id: 100}
    end

    test "update_group_keys stores entries indexed by session_id",
         %{handler: handler, session_id: session_id, group_id: group_id} do
      assert Map.has_key?(handler.group_keys, session_id)
      assert handler.group_keys[session_id].group_id == group_id
    end

    test "group message is decrypted and processed (no reply)",
         %{handler: handler, enc_key: enc_key, session_id: session_id} do
      # Build a group invoke_request (toggle OnOff on endpoint 1)
      invoke_req = %IM.InvokeRequest{
        invoke_requests: [%{path: %{endpoint: 1, cluster: 0x0006, command: 2}, fields: nil}]
      }

      payload = IM.encode(invoke_req)

      frame = build_group_frame(session_id, enc_key, :invoke_request, payload, 42)

      {actions, _handler} = MessageHandler.handle_frame(handler, frame)

      # No reply for group messages
      assert actions == []
    end

    test "group message for unknown session returns error",
         %{handler: handler, enc_key: enc_key} do
      invoke_req = %IM.InvokeRequest{
        invoke_requests: [%{path: %{endpoint: 1, cluster: 0x0006, command: 2}, fields: nil}]
      }

      payload = IM.encode(invoke_req)

      # Use a session_id that doesn't match any group key
      frame = build_group_frame(99999, enc_key, :invoke_request, payload, 42)

      {actions, _handler} = MessageHandler.handle_frame(handler, frame)
      assert [{:error, :unknown_group_session}] = actions
    end

    test "group message with wrong key fails decryption",
         %{handler: handler, session_id: session_id} do
      invoke_req = %IM.InvokeRequest{
        invoke_requests: [%{path: %{endpoint: 1, cluster: 0x0006, command: 2}, fields: nil}]
      }

      payload = IM.encode(invoke_req)

      # Use a different encryption key
      wrong_key = :crypto.strong_rand_bytes(16)
      frame = build_group_frame(session_id, wrong_key, :invoke_request, payload, 42)

      {actions, _handler} = MessageHandler.handle_frame(handler, frame)
      assert [{:error, :authentication_failed}] = actions
    end

    test "group write_request is processed without reply",
         %{handler: handler, enc_key: enc_key, session_id: session_id} do
      # Seed ACL for group auth_mode (auth_mode: 3)
      acl_name = TestLight.__process_name__(0, :access_control)

      group_acl = %{
        privilege: 3,
        auth_mode: 3,
        subjects: nil,
        targets: nil,
        fabric_index: 0
      }

      GenServer.call(acl_name, {:write_attribute, :acl, [group_acl]})

      write_req = %IM.WriteRequest{
        write_requests: [
          %{path: %{endpoint: 1, cluster: 0x0006, attribute: 0}, value: {:bool, true}, version: 0}
        ]
      }

      payload = IM.encode(write_req)

      frame = build_group_frame(session_id, enc_key, :write_request, payload, 43)

      {actions, _handler} = MessageHandler.handle_frame(handler, frame)
      assert actions == []
    end
  end

  # ── Group frame builder ──────────────────────────────────────────

  defp build_group_frame(session_id, encrypt_key, opcode_name, payload, counter) do
    header = %Header{
      session_id: session_id,
      message_counter: counter,
      source_node_id: 42,
      dest_group_id: 100,
      privacy: false,
      session_type: :group
    }

    opcode_num = ProtocolID.opcode(:interaction_model, opcode_name)

    proto = %ProtoHeader{
      initiator: true,
      opcode: opcode_num,
      exchange_id: 1,
      protocol_id: ProtocolID.protocol_id(:interaction_model),
      payload: payload
    }

    nonce =
      MessageCodec.build_nonce(
        encode_group_security_flags(header),
        counter,
        42
      )

    IO.iodata_to_binary(MessageCodec.encode_encrypted(header, proto, encrypt_key, nonce))
  end

  defp encode_group_security_flags(%Header{} = h) do
    import Bitwise
    p = if h.privacy, do: 0x80, else: 0
    c = if h.control_message, do: 0x40, else: 0
    st = if h.session_type == :group, do: 1, else: 0
    p ||| c ||| st
  end
end
