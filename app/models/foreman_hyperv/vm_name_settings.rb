# frozen_string_literal: true

module ForemanHyperv
  # The name a new machine is created under: the short name (first label) or
  # the fully qualified name as given. Blank stores the short default, so
  # every resource already saved names its machines by short name.
  module VMNameSettings
    extend ActiveSupport::Concern

    VM_NAME_STYLES = %w[short fqdn].freeze

    VM_NAME_BLANK_REFUSAL = N_('A virtual machine needs a name, and "%{name}" gives none. Nothing was created.')

    included do
      validate :hyperv_vm_name_style_shape
    end

    def hyperv_vm_name_style
      attrs[:hyperv_vm_name_style].presence || 'short'
    end

    def hyperv_vm_name_style=(value)
      attrs[:hyperv_vm_name_style] = value.to_s.strip.downcase.presence
    end

    # The name of a new machine: the short style drops the domain.
    def vm_name_for_create(name)
      chosen = hyperv_vm_name_style == 'fqdn' ? name : name.to_s.split('.').first
      raise ForemanHyperv::OperationRefused.new(VM_NAME_BLANK_REFUSAL, name: name.to_s) if chosen.blank?

      chosen
    end

    private

    def hyperv_vm_name_style_shape
      value = attrs[:hyperv_vm_name_style]
      return if value.nil? || VM_NAME_STYLES.include?(value)

      errors.add(:hyperv_vm_name_style,
                 format(_('%{style} is not a VM name style: short or fqdn'), style: value.inspect))
    end
  end
end
