# frozen_string_literal: true

module ForemanHyperv
  # Exempts the boot-disk pull path from ForceSsl only when plain HTTP pull is explicitly configured.
  module ForceSslExtension
    BOOTDISK_PULL_PATH = %r{\A/bootdisk-pull/[0-9a-f]{32}\.iso\z}

    def allows_http?
      return true if bootdisk_pull_allows_http?

      super
    end

    private

    def bootdisk_pull_allows_http?
      @request.path_info.to_s.match?(BOOTDISK_PULL_PATH) &&
        Foreman::Cast.to_bool(Setting[:hyperv_bootdisk_allow_http_pull]) == true &&
        Setting[:hyperv_bootdisk_pull_ca_thumbprint].to_s.strip.empty? &&
        Setting[:hyperv_bootdisk_pull_base_url].to_s.strip.downcase.start_with?('http://')
    end
  end
end
