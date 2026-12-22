defmodule MatterEx.CASETest do
  use ExUnit.Case, async: true

  alias MatterEx.CASE
  alias MatterEx.CASE.Messages
  alias MatterEx.Crypto.Certificate
  alias MatterEx.TestFabric

  @ipk :crypto.strong_rand_bytes(16)
  @fabric_id 1

  @fabric TestFabric.new(@fabric_id)

  # Options: :credentials ({noc, private_key}), :icac, :root_public_key.
  defp new_device(node_id, session_id, opts \\ []) do
    {noc, priv} =
      Keyword.get_lazy(opts, :credentials, fn -> TestFabric.noc(@fabric, node_id) end)

    CASE.new_device(
      noc: noc,
      icac: opts[:icac],
      private_key: priv,
      ipk: @ipk,
      root_public_key: Keyword.get(opts, :root_public_key, @fabric.root_public_key),
      node_id: node_id,
      fabric_id: @fabric_id,
      local_session_id: session_id
    )
  end

  defp new_initiator(node_id, session_id, peer_node_id, opts \\ []) do
    {noc, priv} =
      Keyword.get_lazy(opts, :credentials, fn -> TestFabric.noc(@fabric, node_id) end)

    CASE.new_initiator(
      noc: noc,
      icac: opts[:icac],
      private_key: priv,
      ipk: Keyword.get(opts, :ipk, @ipk),
      root_public_key: Keyword.get(opts, :root_public_key, @fabric.root_public_key),
      node_id: node_id,
      fabric_id: @fabric_id,
      local_session_id: session_id,
      peer_node_id: peer_node_id,
      peer_fabric_id: @fabric_id
    )
  end

  # Runs CASE until one side finishes or refuses. Returns which side did and
  # its result.
  defp handshake(device, init) do
    {:send, :case_sigma1, sigma1, init} = CASE.initiate(init)
    {:reply, :case_sigma2, sigma2, device} = CASE.handle(device, :case_sigma1, sigma1)

    case CASE.handle(init, :case_sigma2, sigma2) do
      {:send, :case_sigma3, sigma3, _init} -> {:device, CASE.handle(device, :case_sigma3, sigma3)}
      error -> {:initiator, error}
    end
  end

  # ── Constructor tests ──────────────────────────────────────────

  describe "constructors" do
    test "new_device creates idle state" do
      device = new_device(1, 10)
      assert device.role == :device
      assert device.state == :idle
      assert device.node_id == 1
      assert device.local_session_id == 10
    end

    test "new_initiator creates idle state with peer info" do
      init = new_initiator(2, 20, 1)
      assert init.role == :initiator
      assert init.state == :idle
      assert init.node_id == 2
      assert init.peer_node_id == 1
      assert init.peer_fabric_id == @fabric_id
    end
  end

  # ── Initiate tests ─────────────────────────────────────────────

  describe "initiate" do
    test "produces Sigma1 payload" do
      init = new_initiator(2, 20, 1)

      {:send, :case_sigma1, payload, init} = CASE.initiate(init)

      assert init.state == :sigma1_sent
      assert is_binary(payload)
      assert byte_size(init.eph_pub) == 65

      {:ok, sigma1} = Messages.decode_sigma1(payload)
      assert byte_size(sigma1.initiator_random) == 32
      assert sigma1.initiator_session_id == 20
      assert byte_size(sigma1.destination_id) == 32
      assert sigma1.initiator_eph_pub == init.eph_pub
    end
  end

  # ── Full handshake ─────────────────────────────────────────────

  describe "full handshake" do
    test "device and initiator establish matching sessions" do
      device = new_device(1, 10)
      init = new_initiator(2, 20, 1)

      # Initiator sends Sigma1
      {:send, :case_sigma1, sigma1, init} = CASE.initiate(init)

      # Device processes Sigma1 → replies Sigma2
      {:reply, :case_sigma2, sigma2, device} = CASE.handle(device, :case_sigma1, sigma1)
      assert device.state == :sigma2_sent

      # Initiator processes Sigma2 → sends Sigma3
      {:send, :case_sigma3, sigma3, init} = CASE.handle(init, :case_sigma2, sigma2)
      assert init.state == :sigma3_sent

      # Device processes Sigma3 → established
      {:established, :status_report, sr_payload, device_session, device} =
        CASE.handle(device, :case_sigma3, sigma3)

      assert device.state == :established

      # Initiator processes StatusReport → established
      {:established, init_session, init} = CASE.handle(init, :status_report, sr_payload)
      assert init.state == :established

      # Sessions have matching cross-wise keys
      assert device_session.encrypt_key == init_session.decrypt_key
      assert device_session.decrypt_key == init_session.encrypt_key

      # Session IDs are correct
      assert device_session.local_session_id == 10
      assert device_session.peer_session_id == 20
      assert init_session.local_session_id == 20
      assert init_session.peer_session_id == 10
    end

    test "attestation challenges match" do
      device = new_device(1, 10)
      init = new_initiator(2, 20, 1)

      {:send, :case_sigma1, sigma1, init} = CASE.initiate(init)
      {:reply, :case_sigma2, sigma2, device} = CASE.handle(device, :case_sigma1, sigma1)
      {:send, :case_sigma3, sigma3, init} = CASE.handle(init, :case_sigma2, sigma2)

      {:established, :status_report, sr, device_session, _device} =
        CASE.handle(device, :case_sigma3, sigma3)

      {:established, init_session, _init} = CASE.handle(init, :status_report, sr)

      assert device_session.attestation_challenge == init_session.attestation_challenge
      assert byte_size(device_session.attestation_challenge) == 16
    end

    test "node IDs are set on sessions" do
      device = new_device(1, 10)
      init = new_initiator(2, 20, 1)

      {:send, :case_sigma1, sigma1, init} = CASE.initiate(init)
      {:reply, :case_sigma2, sigma2, device} = CASE.handle(device, :case_sigma1, sigma1)
      {:send, :case_sigma3, sigma3, init} = CASE.handle(init, :case_sigma2, sigma2)

      {:established, :status_report, sr, device_session, _device} =
        CASE.handle(device, :case_sigma3, sigma3)

      {:established, init_session, _init} = CASE.handle(init, :status_report, sr)

      assert device_session.local_node_id == 1
      assert device_session.peer_node_id == 2
      assert init_session.local_node_id == 2
      assert init_session.peer_node_id == 1
    end
  end

  # ── Error cases ────────────────────────────────────────────────

  describe "error cases" do
    test "wrong IPK causes destination_id mismatch" do
      device = new_device(1, 10)

      # Initiator uses different IPK — destination_id won't match because
      # it's derived from HMAC-SHA256(IPK, ...)
      init = new_initiator(2, 20, 1, ipk: :crypto.strong_rand_bytes(16))

      {:send, :case_sigma1, sigma1, _init} = CASE.initiate(init)
      # Device rejects Sigma1 because destination_id doesn't match
      assert {:error, :destination_mismatch} = CASE.handle(device, :case_sigma1, sigma1)
    end

    test "wrong private key causes signature verification failure" do
      device = new_device(1, 10)

      # Initiator has mismatched NOC (public key) and private key
      # NOC contains real_pub, but initiator signs with wrong_priv
      {_wrong_pub, wrong_priv} = Certificate.generate_keypair()
      {real_pub, _real_priv} = Certificate.generate_keypair()
      {noc, nil} = TestFabric.noc(@fabric, 2, public_key: real_pub)
      init = new_initiator(2, 20, 1, credentials: {noc, wrong_priv})

      # Device decrypts successfully (same shared_secret) but signature check fails
      assert {:device, {:error, :signature_verification_failed}} = handshake(device, init)
    end

    test "unexpected message returns error" do
      device = new_device(1, 10)
      assert {:error, :unexpected_message} = CASE.handle(device, :case_sigma3, <<>>)
    end

    test "device in idle rejects sigma3" do
      device = new_device(1, 10)
      assert {:error, :unexpected_message} = CASE.handle(device, :case_sigma3, <<0>>)
    end

    test "initiator in idle rejects sigma2" do
      init = new_initiator(2, 20, 1)
      assert {:error, :unexpected_message} = CASE.handle(init, :case_sigma2, <<0>>)
    end

    test "device rejects unexpected case_sigma2_resume opcode" do
      device = new_device(1, 10)
      assert {:error, :unexpected_message} = CASE.handle(device, :case_sigma2_resume, <<0>>)
    end
  end

  # ── Peer certificates ──────────────────────────────────────

  describe "peer certificates" do
    test "may chain to the root through an ICAC, with CATs for the ACL" do
      icac = TestFabric.icac(@fabric)
      device_credentials = TestFabric.noc(@fabric, 1, issuer: icac.issuer)
      init_credentials = TestFabric.noc(@fabric, 2, issuer: icac.issuer, cats: [0x0001_0001])

      device = new_device(1, 10, credentials: device_credentials, icac: icac.tlv)
      init = new_initiator(2, 20, 1, credentials: init_credentials, icac: icac.tlv)

      assert {:device, {:established, :status_report, _sr, session, _device}} =
               handshake(device, init)

      assert session.peer_subjects == [2, 0xFFFF_FFFD_0001_0001]
    end

    test "the device refuses an initiator whose NOC another root signed" do
      # Anyone holding the fabric's IPK can make a NOC for the administrator's
      # node id and sign Sigma3 with it.
      forged = TestFabric.noc(TestFabric.new(@fabric_id), 2)

      assert {:device, {:error, :invalid_certificate}} =
               handshake(new_device(1, 10), new_initiator(2, 20, 1, credentials: forged))
    end

    test "the initiator refuses a device whose NOC another root signed" do
      forged = TestFabric.noc(TestFabric.new(@fabric_id), 1)

      assert {:initiator, {:error, :invalid_certificate}} =
               handshake(new_device(1, 10, credentials: forged), new_initiator(2, 20, 1))
    end

    test "the initiator refuses a NOC for another node than it asked for" do
      other_node = TestFabric.noc(@fabric, 3)

      assert {:initiator, {:error, :invalid_certificate}} =
               handshake(new_device(1, 10, credentials: other_node), new_initiator(2, 20, 1))
    end

    test "the device refuses a NOC for another fabric under the same root" do
      other_fabric = TestFabric.noc(@fabric, 2, fabric_id: 2)

      assert {:device, {:error, :invalid_certificate}} =
               handshake(new_device(1, 10), new_initiator(2, 20, 1, credentials: other_fabric))
    end

    test "the device refuses every initiator without a root key" do
      device = %{new_device(1, 10, root_public_key: nil) | skip_dest_check: true}

      assert {:device, {:error, :invalid_certificate}} =
               handshake(device, new_initiator(2, 20, 1))
    end
  end

  # ── Resumption fallback ─────────────────────────────────────

  describe "resumption fallback" do
    test "Sigma1 with resumption fields succeeds with full CASE" do
      device = new_device(1, 10)
      init = new_initiator(2, 20, 1)

      # Initiate normal Sigma1
      {:send, :case_sigma1, sigma1_payload, init} = CASE.initiate(init)

      # Inject resumption fields into the Sigma1 payload
      sigma1_with_resume = inject_resumption_fields(sigma1_payload)
      {:ok, sigma1_resumed} = Messages.decode_sigma1(sigma1_with_resume)
      assert sigma1_resumed.resumption_id != nil

      # Device processes Sigma1 with resumption → falls back to full Sigma2
      {:reply, :case_sigma2, sigma2, device} =
        CASE.handle(device, :case_sigma1, sigma1_with_resume)

      assert device.state == :sigma2_sent

      # Update initiator transcript to match what the device saw
      init = %{init | transcript: sigma1_with_resume}

      # Rest of handshake proceeds normally
      {:send, :case_sigma3, sigma3, _init} = CASE.handle(init, :case_sigma2, sigma2)

      {:established, :status_report, _sr, _session, device} =
        CASE.handle(device, :case_sigma3, sigma3)

      assert device.state == :established
    end

    test "decode_sigma1 extracts resumption fields" do
      init = new_initiator(2, 20, 1)
      {:send, :case_sigma1, sigma1_payload, _init} = CASE.initiate(init)

      sigma1_with_resume = inject_resumption_fields(sigma1_payload)
      {:ok, decoded} = Messages.decode_sigma1(sigma1_with_resume)

      assert byte_size(decoded.resumption_id) == 16
      assert byte_size(decoded.initiator_resume_mic) == 16
    end
  end

  # Inject fake resumption fields (tags 6, 7) into an encoded Sigma1 TLV struct.
  # Insert context-tagged byte strings before the end-of-container marker (0x18).
  defp inject_resumption_fields(sigma1_payload) do
    # TLV struct ends with 0x18 (end-of-container)
    prefix_size = byte_size(sigma1_payload) - 1
    <<prefix::binary-size(prefix_size), 0x18>> = sigma1_payload

    resumption_id = :crypto.strong_rand_bytes(16)
    resume_mic = :crypto.strong_rand_bytes(16)

    # Control byte 0x30 = context-specific tag (001) + byte string 1-byte length (10000)
    field6 = <<0x30, 0x06, 16>> <> resumption_id
    field7 = <<0x30, 0x07, 16>> <> resume_mic

    prefix <> field6 <> field7 <> <<0x18>>
  end
end
