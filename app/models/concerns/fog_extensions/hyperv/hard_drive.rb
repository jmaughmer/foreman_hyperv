# frozen_string_literal: true

module FogExtensions
  module Hyperv
    module HardDrive
      extend ActiveSupport::Concern

      # Survives the volume-assignment pass so placement validation can read it;
      # not a declared fog attribute, so it stays out of the composed request.
      attr_accessor :datastore

      # The SCVMM disk shape rides the form rows as plain keys — the
      # lifecycle's gate and the wire read them from the submitted
      # compute_attributes, never from this object — so the accessors only
      # let the form render against it. The same posture datastore rides:
      # not declared fog attributes, so they stay out of the composed
      # request.
      attr_accessor :bus, :lun, :size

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

      # SCVMM: a persisted disk row is immutable across edits except its size,
      # which grows through the online expand (the form disables the other
      # knobs; the save surface refuses a shrink, refuses a non-whole-GiB
      # growth, and no-ops an unchanged size) — so identity plus the submitted
      # size are the honest change-detect facts on this channel.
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
