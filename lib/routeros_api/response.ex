defmodule RouterosApi.Response do
  @moduledoc """
  Response parsing for MikroTik RouterOS API.

  Converts raw sentence data into Elixir-friendly structures.

  ## Response Format

  RouterOS responses consist of sentences with status words:
  - `!done` - Successful completion
  - `!trap` - Error from RouterOS
  - `!fatal` - Fatal error (the router closes the connection)
  - `!empty` - No results (RouterOS 7.18+)

  Data attributes are in the format `=key=value`.

  ## Boolean coercion

  RouterOS sends every value as a string. Values of known boolean
  properties (`disabled`, `dynamic`, `running`, `invalid`, ...) are
  converted to `true` or `false` when they are `"true"`, `"false"`,
  `"yes"`, or `"no"`. Every other property, including free-text properties
  such as `name` and `comment`, is returned exactly as the router sent it.

  A boolean property missing from the list is returned as a string. See
  `boolean_property?/1` for the full list. Pass `coerce: false` to return
  every value as a string.

  ## Examples

      # Input: [["!done", "=name=ether1", "=type=ether"]]
      # Output: {:ok, [%{"name" => "ether1", "type" => "ether"}]}

      # Input: [["!trap", "=message=no such item"]]
      # Output: {:error, %RouterosApi.Error{type: :trap, message: "no such item"}}
  """

  alias RouterosApi.Error

  # Properties RouterOS reports as booleans in every menu where they appear.
  # Sources: the output of RouterOS 6.42 and 7.25 routers, and the settable
  # properties of RouterOS 7.25.2 (`/console/inspect`, via the tikoci/restraml
  # OpenAPI schema) whose only values are `yes` and `no` in every menu.
  # Properties that are enums in some menus (`enabled` can be `auto`,
  # `use-peer-dns` can be `exclusively`, `ppk` can be `psk`, ...) are left out
  # so a property never mixes booleans and strings.
  @boolean_properties MapSet.new(~w(
    2g-probe-delay accept accept-dynamic-neighbors accept-empty-service
    accept-icmp-time-exceeded accept-prefix-without-address accept-source-route accept-untagged
    accounting accounting-backup acme-plain active active-ipv4 active-ipv6 active-mode add-arp
    add-dns-entries add-mac-cookie add-relay-info add-sni add-topics-string
    advertise-mac-address afc allow-disable-external-interface allow-dual-stack-queue
    allow-etherboot allow-fast-path allow-flashfig allow-guests allow-overwrite
    allow-reconfigure allow-remote-requests allow-roaming allow-rollover allow-sharedkey
    allow-target always-broadcast always-compare-med always-from-cache anonymous
    apply-default-configuration arp-accept arp-gratuitous arp-inspection asra authenticate
    authority authorization auto-connect auto-isolate auto-link-local auto-mac
    auto-media-sharing auto-negotiation auto-send-supout auto-smb-sharing auto-update
    automatic-supout autonomous available bgp-atomic-aggregate block-access blocked bpdu-guard
    bridge-fast-path-active bridge-port-trusted broadcast-flood bsd-syslog bsm-forward-back
    builtin cache-on-disk cake-autorate-ingress cake-nat cake-wash channel.afc
    channel.deprioritize-unii-3-4 channel.preamble-puncturing channel.save-selected
    check-capabilities clamp-tcp-mss client-isolation client-to-client-forwarding codel-ecn
    complete compress compression configuration.hide-ssid configuration.station-roaming
    conflict-detection connect connection cpu-overtemp-check crc-errors crl crl-download
    crl-plain crl-use crp-advertise-contained datapath.client-isolation
    datapath.client-to-client-forwarding datapath.local-forwarding default
    default-authentication default-forwarding deprecated deprioritize-unii-3-4 DHCP dhcp
    dhcp-snooping dhcp6-pd-preferred dhcpv6-snooping dhcpv6-use-radius dial-on-demand
    disable-csma disable-ipv6 disable-link-local-address disable-pmkid disable-running-check
    disable-security-rules disabled disconnect-notify disk-stop-on-full distribute-for-default
    dns-none dont-require-permissions dst-active dst-address-mask dying-gasp dynamic
    eap-accounting eap-radius-accounting early-failure-detection early-success-detection ecmp
    email-start-tls enable-ipv6-accounting enable-nstreme enable-polling enable-tun-ipv6 esr
    eui-64 expired external-antenna fast-forward fast-leave filter-stream first-forwarded forbid
    forbid-bfd force forward forward-reserved-addresses forwarding fq-codel-ecn fragment ft
    ft-over-ds ft-preserve-vlanid full-duplex graphs-plain graphs-secure hide-ssid hotspot20
    hotspot20-dgaf hw hwmp-preq-destination-only hwmp-preq-reply-and-forward iburst icmp-code
    icmp-errors-use-inbound-interface-address icmp-type igmp-snooping igmp-type
    ignore-as-path-len ignore-ia-na-bindings ignore-initial-down ignore-initial-up
    ignore-remote-image-change inactive index-plain index-secure ingress-filtering
    install-hotspot-queue install-once internet interworking.esr interworking.hotspot20
    interworking.hotspot20-dgaf interworking.internet interworking.uesa
    interworking.wan-at-capacity interworking.wan-symmetric invalid ip-forward ip-header-length
    ip-source-guard ip-total-length ipv4-fast-path-active ipv4-fasttrack-active ipv6
    ipv6-fast-path-active ipv6-fasttrack-active ipv6-only-preferred is-multicast iscsi-export
    isolate-controllers isolation issued join-tracking-support keep-old-configuration
    known-hosts-validation last-forwarded lbt-enabled learning legacy liberal-tcp-tracking
    link-local listen lldp-mac-phy-config lldp-max-frame-size lldp-med lldp-vlan-info
    local-address-as-src-ip local-forwarding lock-to-caps-man log log-script-errors logging
    loop-detect loose-tcp-tracking managed managed-address-configuration manycast
    match-subdomain mdix-enable measure-out-of-order media-sharing memory-scroll
    memory-stop-on-full mesh-portal mlag-lacp-fallback mld-static mlo mount-filesystem
    mount-read-only multicast multicast-querier multihop multiple-channels mvrp nat-dst-address
    nat-dst-port nat-events nat-src-address nat-src-port nat-traversal network-outgoing-access
    nfs-sharing no-dad ntp-none null-modem nvme-tcp-export on-link on-smart-card
    one-session-per-host only-headers only-if-mac-available other-configuration
    output.as-override output.keep-sent-attributes output.network-blackhole
    output.no-client-to-client-reflection output.no-early-cut output.remove-private-as
    packet-sampling passthrough paypal-allow paypal-use-sandbox periodic-inform-enabled persist
    poison-reverse polling preamble-puncturing preemption-mode private-key privileged
    propagate-ttl published querier-uses-bridge-address quick-show-frame ra-guard radius
    radius-accounting radius-eap-accounting radius-mac-accounting radius-mac-authentication
    raid-member-failed random-source-port randomise-ports rapid-commit read-access read-only
    receive-all receive-enabled receive-errors record-route redistribute-bgp
    redistribute-connected redistribute-other-ospf redistribute-rip redistribute-static remember
    remote-ipv6-prefix-reuse remove-branding remove-sent-sms-after-send reoptimize-paths
    require-client-certificate require-encryption require-peer-certificate responder rest-plain
    rest-secure restricted-role restricted-tcn route-cache route-nopull routerboard
    rp-static-override rrm running same-not-by-dst sanitize-names save-selected scep-plain
    secondary-standby secure-redirects security.disable-pmkid security.eap-accounting
    security.eap-radius-accounting security.ft security.ft-over-ds security.ft-preserve-vlanid
    send-initial-contact send-redirects send-targeted serialize-connections set-system-time
    sfp-ignore-rx-los show-at-cli-login show-at-login show-dummy-rule show-in-webfig
    single-process sip-direct-media slave slaves-static smb-encryption smb-server-encryption
    smb-sharing sms-read special-footer split-horizon split-user-domain spoof-gps
    src-address-mask ssid-all ssl ssl-verify start-on-boot static static-virtual
    steering.2g-probe-delay steering.rrm steering.wnm stop-on-unhealthy store-on-disk
    store-relayed-bindings streaming-enabled strong-crypto support-broadband-tr101 swap
    switch-to-spt sync-connection-tracking sys-init-time system-dns tag-stacking tcp-ack-num
    tcp-seq-num tcp-syncookies template time-zone-autodetect transparent-proxy trusted
    trusted-arp trusted-dhcpv6 trusted-ra tunnel udp-compute-checksum udp-length uesa
    unknown-multicast-flood unknown-unicast-flood unmanaged-mode update-time upstream use-bfd
    use-circuit-id-in-nas-port-id use-cspf use-dn use-explicit-null use-framed-as-classless
    use-hold use-https use-interface-duid use-ip-firewall use-ip-firewall-for-pppoe
    use-ip-firewall-for-vlan use-l2-specific-sublayer use-local-address use-local-clock
    use-network-apn use-peer-ntp use-profiles use-reconfigure use-service-tag use-src-mac
    use-udp v3-checksum-as-v2 validate-server-duid verify-client-certificate verify-doh-cert
    verify-server-address-from-certificate verify-server-certificate vlan-filtering wait
    wan-at-capacity wan-symmetric watchdog-timer wds-ignore-ssid webfig-plain webfig-secure
    will-retain wnm write-access xauth-use-radius
  ))

  @type option :: {:coerce, boolean()}

  @doc """
  Parses a block of sentences into structured data.

  Returns `{:ok, data}` on success or `{:error, error}` on failure.

  ## Options

  - `:coerce` - Convert known boolean properties to booleans (default: `true`)

  ## Examples

      iex> RouterosApi.Response.parse([["!done", "=name=ether1", "=type=ether"]])
      {:ok, [%{"name" => "ether1", "type" => "ether"}]}

      iex> RouterosApi.Response.parse([["!done"]])
      {:ok, []}
  """
  @spec parse([[String.t()]], [option()]) :: {:ok, [map()]} | {:error, Error.t()}
  def parse(sentences, opts \\ []) when is_list(sentences) do
    cond do
      fatal = Enum.find(sentences, &("!fatal" in &1)) ->
        {:error, sentence_error(fatal, :fatal)}

      trap = Enum.find(sentences, &("!trap" in &1)) ->
        {:error, sentence_error(trap, :trap)}

      true ->
        data =
          sentences
          |> Enum.filter(&data_sentence?/1)
          |> Enum.map(&parse_sentence(&1, opts))

        {:ok, data}
    end
  end

  @doc """
  Parses a single sentence into a map.

  Filters out status words and converts attributes to key-value pairs.
  Accepts the same options as `parse/2`.

  ## Examples

      iex> RouterosApi.Response.parse_sentence(["=name=ether1", "=type=ether"])
      %{"name" => "ether1", "type" => "ether"}

      iex> RouterosApi.Response.parse_sentence(["!done", "=name=value"])
      %{"name" => "value"}

      iex> RouterosApi.Response.parse_sentence(["=disabled=false", "=comment=no"])
      %{"disabled" => false, "comment" => "no"}

      iex> RouterosApi.Response.parse_sentence(["=disabled=false"], coerce: false)
      %{"disabled" => "false"}
  """
  @spec parse_sentence([String.t()], [option()]) :: map()
  def parse_sentence(words, opts \\ []) when is_list(words) do
    words
    |> Enum.reject(&status_word?/1)
    |> Enum.map(&parse_attribute(&1, opts))
    |> Enum.reject(&is_nil/1)
    |> Map.new()
  end

  @doc """
  Parses an attribute string into a {key, value} tuple.
  Accepts the same options as `parse/2`.

  ## Examples

      iex> RouterosApi.Response.parse_attribute("=name=ether1")
      {"name", "ether1"}

      iex> RouterosApi.Response.parse_attribute("=disabled=false")
      {"disabled", false}

      iex> RouterosApi.Response.parse_attribute("=running=true")
      {"running", true}

      iex> RouterosApi.Response.parse_attribute("=comment=true")
      {"comment", "true"}
  """
  @spec parse_attribute(String.t(), [option()]) :: {String.t(), term()} | nil
  def parse_attribute(word, opts \\ [])

  def parse_attribute("=" <> rest, opts) do
    case String.split(rest, "=", parts: 2) do
      [key, value] ->
        if Keyword.get(opts, :coerce, true),
          do: {key, coerce_value(key, value)},
          else: {key, value}

      [key] ->
        {key, ""}

      _ ->
        nil
    end
  end

  def parse_attribute(_word, _opts), do: nil

  @doc """
  Coerces the value of property `key`.

  Returns a boolean for `"true"`, `"yes"`, `"false"`, and `"no"` when `key`
  is a known boolean property (see `boolean_property?/1`). Returns any other
  value unchanged.

  ## Examples

      iex> RouterosApi.Response.coerce_value("disabled", "true")
      true

      iex> RouterosApi.Response.coerce_value("running", "no")
      false

      iex> RouterosApi.Response.coerce_value("comment", "no")
      "no"

      iex> RouterosApi.Response.coerce_value("disabled", "hello")
      "hello"
  """
  @spec coerce_value(String.t(), String.t()) :: String.t() | boolean()
  def coerce_value(key, value) when value in ["true", "yes", "false", "no"] do
    if boolean_property?(key), do: value in ["true", "yes"], else: value
  end

  def coerce_value(_key, value), do: value

  @doc """
  Returns whether `key` is a property that is converted to a boolean.

  ## Examples

      iex> RouterosApi.Response.boolean_property?("disabled")
      true

      iex> RouterosApi.Response.boolean_property?("comment")
      false
  """
  @spec boolean_property?(String.t()) :: boolean()
  def boolean_property?(key), do: MapSet.member?(@boolean_properties, key)

  @doc """
  Checks if a word is a status word.

  ## Examples

      iex> RouterosApi.Response.status_word?("!done")
      true

      iex> RouterosApi.Response.status_word?("=name=value")
      false
  """
  @spec status_word?(String.t()) :: boolean()
  def status_word?("!" <> _), do: true
  def status_word?(_), do: false

  @doc """
  Identifies the type of a sentence based on its status word.

  Returns:
  - `:data` for `!re` (reply/data continues)
  - `:done` for `!done` (success)
  - `:trap` for `!trap` (error)
  - `:fatal` for `!fatal` (fatal error)
  - `:unknown` if no status word found

  ## Examples

      iex> RouterosApi.Response.sentence_type(["!re", "=name=ether1"])
      :data

      iex> RouterosApi.Response.sentence_type(["!done"])
      :done

      iex> RouterosApi.Response.sentence_type(["!trap", "=message=error"])
      :trap

      iex> RouterosApi.Response.sentence_type(["=name=value"])
      :unknown
  """
  @spec sentence_type([String.t()]) :: :data | :done | :trap | :fatal | :unknown
  def sentence_type(sentence) when is_list(sentence) do
    cond do
      Enum.member?(sentence, "!re") -> :data
      Enum.member?(sentence, "!done") -> :done
      Enum.member?(sentence, "!trap") -> :trap
      Enum.member?(sentence, "!fatal") -> :fatal
      true -> :unknown
    end
  end

  ## Private Functions

  # Sentences with attributes are data. Bare status sentences such as
  # `["!done"]` or `["!empty"]` (RouterOS 7.18+) carry no data.
  defp data_sentence?(sentence) do
    Enum.any?(sentence, &String.starts_with?(&1, "=")) or
      not Enum.any?(sentence, &status_word?/1)
  end

  # `!trap` carries `=message=` (and optionally `=category=`); `!fatal`
  # carries the reason as a bare word, e.g. `["!fatal", "not logged in"]`.
  defp sentence_error(sentence, type) do
    message =
      raw_attribute(sentence, "message") ||
        Enum.find(sentence, "Unknown error", &(not String.starts_with?(&1, ["!", "=", "."])))

    details =
      case raw_attribute(sentence, "category") do
        nil -> %{}
        category -> %{category: category}
      end

    Error.new(type, message, details)
  end

  defp raw_attribute(sentence, key) do
    prefix = "=" <> key <> "="

    Enum.find_value(sentence, fn word ->
      if String.starts_with?(word, prefix),
        do: binary_part(word, byte_size(prefix), byte_size(word) - byte_size(prefix))
    end)
  end
end
