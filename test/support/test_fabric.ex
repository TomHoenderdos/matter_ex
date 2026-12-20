defmodule MatterEx.TestFabric do
  @moduledoc false
  # Issues Matter operational certificates for tests: a root (RCAC),
  # intermediates (ICACs) and node certificates (NOCs).

  alias MatterEx.Crypto.{Certificate, KDF, OperationalCertificate}

  defstruct [:id, :rcac, :root_public_key, :root_private_key]

  @doc "A fabric with a root key of its own."
  def new(id \\ 1) do
    {public_key, private_key} = Certificate.generate_keypair()

    root = [rcac_id: 1, fabric_id: id]
    rcac = issue(root, public_key, {root, public_key, private_key}, true)

    %__MODULE__{id: id, rcac: rcac, root_public_key: public_key, root_private_key: private_key}
  end

  @doc """
  A NOC for `node_id` and its private key. Options:

    * `:cats` - CASE Authenticated Tags for the subject
    * `:fabric_id` - the subject's fabric id, if not the fabric's own
    * `:issuer` - the `:issuer` of an ICAC from `icac/2`, to sign with instead
      of the root
    * `:public_key` - the node's key, if it has one (from a CSR)
  """
  def noc(%__MODULE__{} = fabric, node_id, opts \\ []) do
    {public_key, private_key} =
      case Keyword.fetch(opts, :public_key) do
        {:ok, public_key} -> {public_key, nil}
        :error -> Certificate.generate_keypair()
      end

    cats = for cat <- Keyword.get(opts, :cats, []), do: {:case_authenticated_tag, cat}
    subject = [node_id: node_id, fabric_id: Keyword.get(opts, :fabric_id, fabric.id)] ++ cats
    issuer = Keyword.get_lazy(opts, :issuer, fn -> root(fabric) end)

    {issue(subject, public_key, issuer, false), private_key}
  end

  @doc "An ICAC signed by the fabric's root, to pass to `noc/3` as `:issuer`."
  def icac(%__MODULE__{} = fabric, opts \\ []) do
    {public_key, private_key} = Certificate.generate_keypair()
    subject = [icac_id: 2, fabric_id: Keyword.get(opts, :fabric_id, fabric.id)]
    tlv = issue(subject, public_key, root(fabric), true)

    %{tlv: tlv, issuer: {subject, public_key, private_key}}
  end

  @doc "The IPK that CASE uses for this fabric's epoch key (Matter spec 4.16.2.1)."
  def operational_ipk(%__MODULE__{} = fabric, epoch_key) do
    compressed_fabric_id = MatterEx.MDNS.compressed_fabric_id(fabric.root_public_key, fabric.id)
    KDF.hkdf(compressed_fabric_id, epoch_key, "GroupKey v1.0", 16)
  end

  defp root(fabric),
    do: {[rcac_id: 1, fabric_id: fabric.id], fabric.root_public_key, fabric.root_private_key}

  defp issue(subject, public_key, {issuer, issuer_public_key, issuer_private_key}, ca) do
    usages =
      if ca,
        do: [key_usage: [:key_cert_sign, :crl_sign]],
        else: [key_usage: [:digital_signature], ext_key_usage: [:client_auth, :server_auth]]

    %OperationalCertificate{
      # A leading 0x01 keeps the DER INTEGER positive.
      serial: <<1, :crypto.strong_rand_bytes(7)::binary>>,
      issuer: issuer,
      subject: subject,
      not_before: ~U[2026-01-01 00:00:00Z],
      not_after: nil,
      public_key: public_key,
      extensions:
        [basic_constraints: %{ca: ca}] ++
          usages ++
          [
            subject_key_id: OperationalCertificate.key_id(public_key),
            authority_key_id: OperationalCertificate.key_id(issuer_public_key)
          ]
    }
    |> OperationalCertificate.sign(issuer_private_key)
    |> OperationalCertificate.encode()
  end
end
