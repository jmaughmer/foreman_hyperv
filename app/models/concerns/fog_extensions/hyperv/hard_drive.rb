# frozen_string_literal: true

module FogExtensions
  module Hyperv
    module HardDrive
      # Survives the volume-assignment pass so placement validation can read it;
      # not a declared fog attribute, so it stays out of the composed request.
      attr_accessor :datastore

      SIZE_UNITS = %w[MB GB TB].freeze
      SIZE_UNIT_MULTIPLIERS = {
        'MB' => 1_048_576,
        'GB' => 1_073_741_824,
        'TB' => 1_099_511_627_776
      }.freeze

      attr_writer :size_unit

      # Legacy megabyte accessor for API and view callers.
      def size_mb
        size.to_f / 1.megabyte if size
      end

      # The unit of the form value, inferred from a persisted size when needed.
      def size_unit
        unit = @size_unit.to_s.strip.upcase
        return unit if SIZE_UNITS.include?(unit)

        bytes = effective_size_bytes.to_i
        return 'GB' unless bytes.positive?

        if (bytes % 1.terabyte).zero?
          'TB'
        elsif (bytes % 1.gigabyte).zero?
          'GB'
        else
          'MB'
        end
      end

      # The size in the selected unit, rounded only when the bytes are fractional.
      def size_value
        bytes = effective_size_bytes
        return nil unless bytes

        multiplier = SIZE_UNIT_MULTIPLIERS.fetch(size_unit)
        return bytes.to_i / multiplier if (bytes.to_i % multiplier).zero?

        (bytes.to_f / multiplier).round(2)
      end

      def effective_size_bytes
        size || size_bytes
      end

      def size_bytes=(new_size)
        raise ArgumentError, _("Can't modify a physical disk") if disk

        self.vhd ||= Fog::Hyperv::Compute::Vhd.new unless persisted?
        vhd.size = new_size
      end

      def basename
        vhd&.basename
      end

      def basename=(new_basename)
        raise ArgumentError, _("Can't modify a physical disk") if disk

        self.vhd ||= Fog::Hyperv::Compute::Vhd.new unless persisted?
        vhd.basename = new_basename
      end

      # SCVMM: only the size of an existing disk can change, so its id and size are all that is
      # compared.
      def compute_attributes
        return attributes.slice(:id, :size) if service&.scvmm?

        attributes
          .slice(:id, :disk_type, :controller_type, :controller_number, :controller_location)
          .merge(
            {
              basename: basename,
              size_bytes: size_bytes,
              disk_type: respond_to?(:disk_type) ? disk_type : nil
            }.compact
          )
      end
    end
  end
end
