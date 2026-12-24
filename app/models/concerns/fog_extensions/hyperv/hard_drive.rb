# frozen_string_literal: true

module FogExtensions
  module Hyperv
    module HardDrive
      extend ActiveSupport::Concern

      # Survives the volume-assignment pass so placement validation can read it;
      # not a declared fog attribute, so it stays out of the composed request.
      attr_accessor :datastore

      # The SCVMM form keeps MB input; expansion rounds up at the provider boundary.
      def size_mb
        size.to_f / 1.megabyte if size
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
          .slice(:id)
          .merge(
            {
              basename: basename,
              size_bytes: size_bytes
            }.compact
          )
      end
    end
  end
end
