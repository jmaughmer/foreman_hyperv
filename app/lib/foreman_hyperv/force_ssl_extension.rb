# frozen_string_literal: true

module ForemanHyperv
  # Exempts the boot-disk pull path from ForceSsl only when plain HTTP pull is explicitly configured.
  module ForceSslExtension
    BOOTDISK_PULL_PATH = %r{\A/bootdisk-pull/[0-9a-f]{32}\.iso\z}

    def requires_ssl?
      return false if bootdisk_pull_allows_http?

      super
    end

    private

    def bootdisk_pull_allows_http?
      return false unless @request.path_info.to_s.match?(BOOTDISK_PULL_PATH)

      refresh_bootdisk_settings
      return false unless Foreman::Cast.to_bool(Setting[:hyperv_bootdisk_allow_http_pull]) == true
      return false if Setting[:hyperv_bootdisk_pull_ca_thumbprint].to_s.strip.present?

      base = Setting[:hyperv_bootdisk_pull_base_url].to_s.strip
      base = Setting[:unattended_url].to_s.strip if base.empty?
      base.downcase.start_with?('http://')
    end

    # ActionDispatch::SSL runs before ApplicationShared#load_settings, so refresh
    # Foreman's per-worker setting cache before evaluating pull policy on this path.
    def refresh_bootdisk_settings
      return unless defined?(Foreman) && Foreman.respond_to?(:settings)

      settings = Foreman.settings
      settings.load_values if settings.respond_to?(:load_values)
    end
  end
end
