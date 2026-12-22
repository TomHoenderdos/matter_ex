defmodule MatterEx.Crypto.OperationalCertificate do
  @moduledoc """
  Matter operational certificates: RCAC, ICAC and NOC (Matter Core
  Specification, section 6.5 "Operational Certificate Encoding").

  Nodes store and exchange certificates in a compact Matter TLV form, but
  the issuer signs the X.509 DER form of the same certificate. This module
  reads and writes the TLV form and rebuilds the DER form from it, so a
  certificate can be signed and its signature checked.

      {pub, priv} = MatterEx.Crypto.Certificate.generate_keypair()
      key_id = OperationalCertificate.key_id(pub)

      rcac =
        OperationalCertificate.sign(
          %OperationalCertificate{
            serial: <<1>>,
            issuer: [rcac_id: 1],
            subject: [rcac_id: 1],
            not_before: ~U[2026-01-01 00:00:00Z],
            not_after: nil,
            public_key: pub,
            extensions: [
              basic_constraints: %{ca: true},
              key_usage: [:key_cert_sign, :crl_sign],
              subject_key_id: key_id,
              authority_key_id: key_id
            ]
          },
          priv
        )

      tlv = OperationalCertificate.encode(rcac)
      {:ok, ^rcac} = OperationalCertificate.decode(tlv)
      true = OperationalCertificate.verify(rcac, pub)

  ## Distinguished names

  `issuer` and `subject` are keyword lists in certificate order; an
  attribute may repeat (a NOC can carry several CASE Authenticated Tags).
  The Matter attributes take integers: `:node_id`, `:firmware_signing_id`,
  `:icac_id`, `:rcac_id`, `:fabric_id`, `:case_authenticated_tag` and
  `:vid_verification_signer_id`. The X.520 attributes (`:common_name`,
  `:organization_name`, ...) take a UTF-8 string, or `{:printable, string}`
  for a PrintableString.

  ## Extensions

  `extensions` is a keyword list in certificate order:

    * `basic_constraints: %{ca: boolean}`, with `path_len: non_neg_integer`
      when the certificate limits its path length
    * `key_usage: [atom]`, such as `[:digital_signature]`
    * `ext_key_usage: [atom]`, such as `[:client_auth, :server_auth]`
    * `subject_key_id: binary` and `authority_key_id: binary`, 20 bytes each
    * `future: binary` for any other extension, as its DER `Extension`

  ## Validity

  `not_before` and `not_after` are `DateTime`s, or `nil` for X.509's
  "no well-defined expiration date", which the TLV form writes as 0. The
  Matter epoch (2000-01-01) is also 0 and reads back as `nil`.
  """

  import Bitwise

  alias MatterEx.Crypto.Certificate
  alias MatterEx.TLV

  defstruct [
    :serial,
    :issuer,
    :not_before,
    :not_after,
    :subject,
    :public_key,
    :signature,
    extensions: []
  ]

  @type dn :: [{atom(), non_neg_integer() | String.t() | {:printable, String.t()}}]

  @type t :: %__MODULE__{
          serial: binary(),
          issuer: dn(),
          not_before: DateTime.t() | nil,
          not_after: DateTime.t() | nil,
          subject: dn(),
          public_key: binary(),
          signature: binary() | nil,
          extensions: keyword()
        }

  @matter_epoch ~U[2000-01-01 00:00:00Z]

  @x520 <<0x55, 0x04>>
  @matter <<0x2B, 0x06, 0x01, 0x04, 0x01, 0x82, 0xA2, 0x7C, 0x01>>

  # {name, TLV tag, OID, value type}. A string attribute's tag + 0x80 marks a
  # PrintableString.
  @attributes [
    {:common_name, 1, @x520 <> <<3>>, :string},
    {:surname, 2, @x520 <> <<4>>, :string},
    {:serial_number, 3, @x520 <> <<5>>, :string},
    {:country_name, 4, @x520 <> <<6>>, :string},
    {:locality_name, 5, @x520 <> <<7>>, :string},
    {:state_or_province_name, 6, @x520 <> <<8>>, :string},
    {:organization_name, 7, @x520 <> <<10>>, :string},
    {:organizational_unit_name, 8, @x520 <> <<11>>, :string},
    {:title, 9, @x520 <> <<12>>, :string},
    {:name, 10, @x520 <> <<41>>, :string},
    {:given_name, 11, @x520 <> <<42>>, :string},
    {:initials, 12, @x520 <> <<43>>, :string},
    {:generation_qualifier, 13, @x520 <> <<44>>, :string},
    {:dn_qualifier, 14, @x520 <> <<46>>, :string},
    {:pseudonym, 15, @x520 <> <<65>>, :string},
    {:domain_component, 16, <<0x09, 0x92, 0x26, 0x89, 0x93, 0xF2, 0x2C, 0x64, 0x01, 0x19>>,
     :ia5_string},
    {:node_id, 17, @matter <> <<1>>, :uint64},
    {:firmware_signing_id, 18, @matter <> <<2>>, :uint64},
    {:icac_id, 19, @matter <> <<3>>, :uint64},
    {:rcac_id, 20, @matter <> <<4>>, :uint64},
    {:fabric_id, 21, @matter <> <<5>>, :uint64},
    {:case_authenticated_tag, 22, @matter <> <<6>>, :uint32},
    {:vid_verification_signer_id, 23, @matter <> <<7>>, :uint64}
  ]

  @key_usages [
    digital_signature: 0,
    non_repudiation: 1,
    key_encipherment: 2,
    data_encipherment: 3,
    key_agreement: 4,
    key_cert_sign: 5,
    crl_sign: 6,
    encipher_only: 7,
    decipher_only: 8
  ]

  @key_purpose <<0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03>>
  @ext_key_usages [
    {:server_auth, 1, @key_purpose <> <<1>>},
    {:client_auth, 2, @key_purpose <> <<2>>},
    {:code_signing, 3, @key_purpose <> <<3>>},
    {:email_protection, 4, @key_purpose <> <<4>>},
    {:time_stamping, 5, @key_purpose <> <<8>>},
    {:ocsp_signing, 6, @key_purpose <> <<9>>}
  ]

  @ecdsa_with_sha256 <<0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02>>
  @ec_public_key <<0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01>>
  @prime256v1 <<0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07>>
  @basic_constraints <<0x55, 0x1D, 0x13>>
  @key_usage <<0x55, 0x1D, 0x0F>>
  @ext_key_usage <<0x55, 0x1D, 0x25>>
  @subject_key_id <<0x55, 0x1D, 0x0E>>
  @authority_key_id <<0x55, 0x1D, 0x23>>

  @doc "A key identifier as Matter derives it: the SHA-1 of the public key."
  @spec key_id(binary()) :: binary()
  def key_id(public_key), do: :crypto.hash(:sha, public_key)

  @doc """
  Reads a certificate in TLV form. Returns `{:error, :invalid_certificate}`
  for anything that is not a P-256 ECDSA-with-SHA256 Matter certificate.
  """
  @spec decode(term()) :: {:ok, t()} | {:error, :invalid_certificate}
  def decode(tlv) do
    [
      {1, <<_::binary>> = serial},
      {2, 1},
      {3, issuer},
      {4, not_before},
      {5, not_after},
      {6, subject},
      {7, 1},
      {8, 1},
      {9, <<4, _::binary-64>> = public_key},
      {10, [_ | _] = extensions},
      {11, <<_::binary-64>> = signature}
    ] = TLV.decode_ordered(tlv)

    {:ok,
     %__MODULE__{
       serial: serial,
       issuer: decode_dn(issuer),
       not_before: from_matter_time(not_before),
       not_after: from_matter_time(not_after),
       subject: decode_dn(subject),
       public_key: public_key,
       extensions: Enum.map(extensions, &decode_extension/1),
       signature: signature
     }}
  rescue
    _ -> {:error, :invalid_certificate}
  end

  @doc "Writes a signed certificate in TLV form."
  @spec encode(t()) :: binary()
  def encode(%__MODULE__{signature: <<_::binary-64>>} = cert) do
    TLV.encode(%{
      1 => {:bytes, cert.serial},
      2 => {:uint, 1},
      3 => {:list, tlv_form(cert.issuer, &attribute/1)},
      4 => {:uint, matter_time(cert.not_before)},
      5 => {:uint, matter_time(cert.not_after)},
      6 => {:list, tlv_form(cert.subject, &attribute/1)},
      7 => {:uint, 1},
      8 => {:uint, 1},
      9 => {:bytes, cert.public_key},
      10 => {:list, tlv_form(cert.extensions, &extension/1)},
      11 => {:bytes, cert.signature}
    })
  end

  @doc "Signs `cert` with the issuer's private key."
  @spec sign(t(), binary()) :: t()
  def sign(%__MODULE__{} = cert, issuer_private_key) do
    %{cert | signature: Certificate.sign_raw(tbs(cert), issuer_private_key)}
  end

  @doc "Checks the signature of `cert` with the issuer's public key."
  @spec verify(t(), binary()) :: boolean()
  def verify(%__MODULE__{signature: <<_::binary-64>> = signature} = cert, issuer_public_key),
    do: Certificate.verify_raw(tbs(cert), signature, issuer_public_key)

  def verify(%__MODULE__{}, _issuer_public_key), do: false

  @doc """
  Checks an operational certificate chain and returns whom the NOC names.

  `noc` and `icac` are in TLV form. The NOC must be signed by the ICAC, or
  by the root if `icac` is nil, and the ICAC by the root with
  `root_public_key`. The NOC must be a node certificate (not a CA, with
  digitalSignature, clientAuth and serverAuth) that names one operational
  node id, one fabric id and at most three valid CATs; an ICAC must be a CA
  certificate (with keyCertSign) that names that fabric or none. Neither may
  have a critical extension this module does not know. Validity periods are
  not checked.
  """
  @spec verify_noc(term(), term() | nil, binary() | nil) ::
          {:ok,
           %{
             node_id: non_neg_integer(),
             fabric_id: non_neg_integer(),
             case_authenticated_tags: [non_neg_integer()],
             public_key: binary()
           }}
          | {:error, :invalid_certificate}
  def verify_noc(noc, icac, root_public_key) when is_binary(root_public_key) do
    with {:ok, signer_key, signer_fabric_ids} <- noc_signer(icac, root_public_key),
         {:ok, noc} <- decode(noc),
         true <- issued_as?(noc, false, :digital_signature),
         [] <- [:client_auth, :server_auth] -- Keyword.get(noc.extensions, :ext_key_usage, []),
         [node_id] <- Keyword.get_values(noc.subject, :node_id),
         true <- node_id in 0x0000_0000_0000_0001..0xFFFF_FFEF_FFFF_FFFF,
         [fabric_id] <- Keyword.get_values(noc.subject, :fabric_id),
         true <- fabric_id != 0 and signer_fabric_ids in [[], [fabric_id]],
         cats = Keyword.get_values(noc.subject, :case_authenticated_tag),
         true <- valid_cats?(cats),
         true <- verify(noc, signer_key) do
      {:ok,
       %{
         node_id: node_id,
         fabric_id: fabric_id,
         case_authenticated_tags: cats,
         public_key: noc.public_key
       }}
    else
      _ -> {:error, :invalid_certificate}
    end
  end

  def verify_noc(_noc, _icac, _root_public_key), do: {:error, :invalid_certificate}

  @doc "The X.509 DER form of a signed certificate."
  @spec to_der(t()) :: binary()
  def to_der(%__MODULE__{signature: <<_::binary-64>> = signature} = cert) do
    der_signature = Certificate.raw_signature_to_der(signature)

    IO.iodata_to_binary(
      seq([tbs(cert), seq([oid(@ecdsa_with_sha256)]), der(0x03, [0, der_signature])])
    )
  end

  @doc "The DER TBSCertificate, which the signature covers."
  @spec tbs(t()) :: binary()
  def tbs(%__MODULE__{} = cert) do
    IO.iodata_to_binary(
      seq([
        der(0xA0, der(0x02, <<2>>)),
        der(0x02, cert.serial),
        seq([oid(@ecdsa_with_sha256)]),
        seq(der_form(cert.issuer, &attribute/1)),
        seq([der_time(cert.not_before), der_time(cert.not_after)]),
        seq(der_form(cert.subject, &attribute/1)),
        seq([seq([oid(@ec_public_key), oid(@prime256v1)]), der(0x03, [0, cert.public_key])]),
        der(0xA3, seq(der_form(cert.extensions, &extension/1)))
      ])
    )
  end

  # The key that signed the NOC, and the fabric ids the ICAC names.
  defp noc_signer(nil, root_public_key), do: {:ok, root_public_key, []}

  defp noc_signer(icac, root_public_key) do
    with {:ok, icac} <- decode(icac),
         true <- issued_as?(icac, true, :key_cert_sign),
         true <- verify(icac, root_public_key) do
      {:ok, icac.public_key, Keyword.get_values(icac.subject, :fabric_id)}
    end
  end

  # At most three CATs, none with version 0 (the low 16 bits), and no
  # identifier (the high 16 bits) twice.
  defp valid_cats?(cats) do
    identifiers = Enum.map(cats, &(&1 >>> 16))

    length(cats) <= 3 and Enum.all?(cats, &(band(&1, 0xFFFF) != 0)) and
      identifiers == Enum.uniq(identifiers)
  end

  defp issued_as?(cert, ca, usage) do
    match?(%{ca: ^ca}, cert.extensions[:basic_constraints]) and
      usage in Keyword.get(cert.extensions, :key_usage, []) and
      cert.extensions |> Keyword.get_values(:future) |> Enum.all?(&ignorable?/1)
  end

  # X.509 only lets us ignore an unknown extension that is not critical. DER
  # leaves `critical` out when it is false, so the value (an OCTET STRING)
  # then follows the OID. The extension must fill the whole binary, or a peer
  # could hide a critical one behind it.
  defp ignorable?(extension) do
    content =
      case extension do
        <<0x30, size, content::binary-size(size)>> when size < 0x80 -> content
        <<0x30, 0x81, size, content::binary-size(size)>> -> content
        <<0x30, 0x82, size::16, content::binary-size(size)>> -> content
        _ -> <<>>
      end

    match?(<<0x06, size, _oid::binary-size(size), 0x04, _::binary>>, content)
  end

  # ── Both forms ─────────────────────────────────────────────────

  defp tlv_form(items, form), do: Enum.map(items, &elem(form.(&1), 0))
  defp der_form(items, form), do: Enum.map(items, &elem(form.(&1), 1))

  # A DN attribute as a TLV list element and as a DER RDN.
  defp attribute({name, value}) do
    {_name, tag, oid, type} = List.keyfind!(@attributes, name, 0)

    {tlv_tag, tlv_value, der_value} =
      case {type, value} do
        {:string, {:printable, string}} -> {tag ||| 0x80, {:string, string}, der(0x13, string)}
        {:string, string} -> {tag, {:string, string}, der(0x0C, string)}
        {:ia5_string, string} -> {tag, {:string, string}, der(0x16, string)}
        {:uint64, id} -> {tag, {:uint, id}, der(0x0C, hex(id, 16))}
        {:uint32, id} -> {tag, {:uint, id}, der(0x0C, hex(id, 8))}
      end

    {{tlv_tag, tlv_value}, der(0x31, seq([oid(oid), der_value]))}
  end

  # An extension as a TLV list element and as a DER Extension.
  defp extension({:basic_constraints, %{ca: ca} = constraints}) do
    {tlv_path_len, der_path_len} =
      case Map.get(constraints, :path_len) do
        nil -> {%{}, []}
        path_len -> {%{2 => {:uint, path_len}}, [der(0x02, unsigned_integer(path_len))]}
      end

    der_ca = if ca, do: [der(0x01, <<0xFF>>)], else: []

    {{1, {:struct, Map.put(tlv_path_len, 1, {:bool, ca})}},
     x509_extension(@basic_constraints, true, seq(der_ca ++ der_path_len))}
  end

  defp extension({:key_usage, usages}) do
    bits = Enum.map(usages, &Keyword.fetch!(@key_usages, &1))
    flags = Enum.reduce(bits, 0, &(&2 ||| 1 <<< &1))

    {{2, {:uint, flags}}, x509_extension(@key_usage, true, key_usage_bits(bits))}
  end

  defp extension({:ext_key_usage, usages}) do
    rows = Enum.map(usages, &List.keyfind!(@ext_key_usages, &1, 0))

    {{3, {:array, for({_usage, id, _oid} <- rows, do: {:uint, id})}},
     x509_extension(@ext_key_usage, true, seq(for({_usage, _id, oid} <- rows, do: oid(oid))))}
  end

  defp extension({:subject_key_id, id}),
    do: {{4, {:bytes, id}}, x509_extension(@subject_key_id, false, der(0x04, id))}

  defp extension({:authority_key_id, id}),
    do: {{5, {:bytes, id}}, x509_extension(@authority_key_id, false, seq([der(0x80, id)]))}

  defp extension({:future, extension}), do: {{6, {:bytes, extension}}, extension}

  defp matter_time(nil), do: 0
  defp matter_time(%DateTime{} = time), do: DateTime.diff(time, @matter_epoch)

  # ── TLV ────────────────────────────────────────────────────────

  defp decode_dn([_ | _] = attributes), do: Enum.map(attributes, &decode_attribute/1)

  defp decode_attribute({tag, value}) when tag in 1..255 do
    {name, _tag, _oid, type} = List.keyfind!(@attributes, band(tag, 0x7F), 1)

    case {type, band(tag, 0x80) != 0} do
      {:string, true} when is_binary(value) -> {name, {:printable, value}}
      {string, false} when string in [:string, :ia5_string] and is_binary(value) -> {name, value}
      {:uint64, false} when value in 0..0xFFFFFFFFFFFFFFFF -> {name, value}
      {:uint32, false} when value in 0..0xFFFFFFFF -> {name, value}
    end
  end

  defp decode_extension({1, [{1, ca}]}) when is_boolean(ca),
    do: {:basic_constraints, %{ca: ca}}

  defp decode_extension({1, [{1, ca}, {2, path_len}]})
       when is_boolean(ca) and is_integer(path_len) and path_len >= 0,
       do: {:basic_constraints, %{ca: ca, path_len: path_len}}

  defp decode_extension({2, flags}) when flags in 1..0x1FF,
    do: {:key_usage, for({usage, bit} <- @key_usages, band(flags, 1 <<< bit) != 0, do: usage)}

  defp decode_extension({3, [_ | _] = ids}) do
    usages =
      Enum.map(ids, fn {:anonymous, id} ->
        {usage, _id, _oid} = List.keyfind!(@ext_key_usages, id, 1)
        usage
      end)

    {:ext_key_usage, usages}
  end

  defp decode_extension({4, <<_::binary-20>> = id}), do: {:subject_key_id, id}
  defp decode_extension({5, <<_::binary-20>> = id}), do: {:authority_key_id, id}
  defp decode_extension({6, <<0x30, _::binary>> = extension}), do: {:future, extension}

  defp from_matter_time(0), do: nil

  defp from_matter_time(seconds) when seconds in 1..0xFFFFFFFF,
    do: DateTime.add(@matter_epoch, seconds)

  # ── DER ────────────────────────────────────────────────────────

  defp hex(id, digits), do: id |> Integer.to_string(16) |> String.pad_leading(digits, "0")

  # The TLV form writes both "no well-defined expiration date" and the Matter
  # epoch itself as 0, and connectedhomeip turns 0 into 99991231235959Z for
  # either field. Signing the same DER keeps a certificate valid after a TLV
  # round trip.
  defp der_time(time) do
    case {matter_time(time), time} do
      {0, _} -> der(0x18, "99991231235959Z")
      {_, %{year: year}} when year >= 2050 -> der(0x18, Calendar.strftime(time, "%Y%m%d%H%M%SZ"))
      _ -> der(0x17, Calendar.strftime(time, "%y%m%d%H%M%SZ"))
    end
  end

  defp x509_extension(id, true, value),
    do: seq([oid(id), der(0x01, <<0xFF>>), der(0x04, value)])

  defp x509_extension(id, false, value), do: seq([oid(id), der(0x04, value)])

  # A BIT STRING numbers bits from the most significant one, and DER drops
  # trailing zero bits.
  defp key_usage_bits(bits) do
    last = Enum.max(bits)
    size = div(last, 8) + 1
    value = Enum.reduce(bits, 0, &(&2 ||| 1 <<< (size * 8 - 1 - &1)))

    der(0x03, [7 - rem(last, 8), <<value::size(size * 8)>>])
  end

  defp unsigned_integer(value) do
    case :binary.encode_unsigned(value) do
      <<1::1, _::bitstring>> = bytes -> <<0, bytes::binary>>
      bytes -> bytes
    end
  end

  defp seq(items), do: der(0x30, items)
  defp oid(id), do: der(0x06, id)

  defp der(tag, content) do
    content = IO.iodata_to_binary(content)
    [tag, der_length(byte_size(content)), content]
  end

  defp der_length(size) when size < 0x80, do: size

  defp der_length(size) do
    bytes = :binary.encode_unsigned(size)
    [0x80 ||| byte_size(bytes), bytes]
  end
end
