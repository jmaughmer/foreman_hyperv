# frozen_string_literal: true

require 'resolv'

module ForemanHyperv
  # A pure console descriptor: normalization and RDP rendering, with no I/O.
  class ConsoleDescriptor
    DEFAULT_PORT = 2179
    DISPLAY_TYPE = 'hyperv'

    attr_reader :name, :vm_id, :host, :port

    def initialize(name:, vm_id:, host:, port: DEFAULT_PORT)
      @name = name.to_s
      ForemanHyperv::InputValidation.validate_id!(vm_id)
      @vm_id = vm_id.to_s.strip.downcase
      @host = normalize_host(host)
      @port = normalize_port(port)
    end

    def rdp_filename
      base = @name.gsub(/[^A-Za-z0-9._-]+/, '_').sub(/\A\.+/, '')
      base = @vm_id if base.empty? || base == '_'

      "#{base}.rdp"
    end

    def rdp
      lines = [
        "full address:s:#{@host}",
        "server port:i:#{@port}",
        "pcb:s:#{@vm_id}",
        'negotiate security layer:i:0',
        'enablecredsspsupport:i:1',
        'authentication level:i:2',
        'prompt for credentials:i:1',
        'autoreconnection enabled:i:0',
        'redirectclipboard:i:0',
        'redirectprinters:i:0',
        'redirectsmartcards:i:0',
        'redirectcomports:i:0',
        'redirectwebauthn:i:0',
        'drivestoredirect:s:'
      ]
      "#{lines.join("\r\n")}\r\n"
    end

    def to_h
      { type: DISPLAY_TYPE, name: @name, vm_id: @vm_id, host: @host, port: @port,
        rdp_filename: rdp_filename, rdp: rdp }
    end

    def self.freerdp_target(host, port = DEFAULT_PORT)
      return host.to_s if port.to_i == DEFAULT_PORT

      "#{host}:#{port.to_i}"
    end

    def self.freerdp_command(host:, vm_id:, port: DEFAULT_PORT)
      "xfreerdp3 /v:#{freerdp_target(host, port)} /vmconnect:#{vm_id} /cert:tofu"
    end

    private

    def normalize_host(host)
      raw = host.to_s.strip.delete_suffix('.')
      normalized = Resolv::IPv6::Regex.match?(raw) ? "[#{raw}]" : raw
      return normalized if ForemanHyperv::TransportSettings::NODE_OVERRIDE_HOST.match?(normalized)

      raise ArgumentError, "Invalid console host: #{host.inspect}"
    end

    def normalize_port(port)
      value = case port
              when Integer then port
              when String then Integer(port, 10)
              end
      return value if value&.between?(1, 65_535)

      raise ArgumentError, "Invalid console port: #{port.inspect}"
    rescue ArgumentError
      raise ArgumentError, "Invalid console port: #{port.inspect}"
    end
  end
end
