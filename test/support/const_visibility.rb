# frozen_string_literal: true

# Foreman core ships hide_const/show_const with its OWN test suite (core's
# test_helper), and the RPM installs the app, not that suite. The plugin's
# "deployment without the optional gem" tests need the seam, so it rides
# here: remove the constant, run, restore it. Hiding what was never defined
# is a no-op, and showing restores exactly what was hidden.
class Object
  unless method_defined?(:hide_const)
    def hide_const(full_name)
      owner, const = const_owner(full_name)
      return unless owner&.const_defined?(const, false)

      instance_variable_set("@__hidden_#{const}", owner.const_get(const))
      owner.send(:remove_const, const)
    end

    def show_const(full_name)
      owner, const = const_owner(full_name)
      hidden = instance_variable_get("@__hidden_#{const}")
      return if hidden.nil? || owner.nil?

      owner.const_set(const, hidden)
      instance_variable_set("@__hidden_#{const}", nil)
    end

    private

    def const_owner(full_name)
      parts = full_name.to_s.split('::')
      parts.shift if parts.first.to_s.empty?
      const = parts.pop
      owner = parts.inject(Object) { |ns, part| ns.const_defined?(part, false) ? ns.const_get(part) : nil }
      [owner, const]
    end
  end
end
