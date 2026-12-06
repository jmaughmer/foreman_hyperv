# frozen_string_literal: true

# The switch map, keyed by its own truth: a host whose read did not answer
# holds null, never []. Consumers distinguish present, proven absent, and unknown.
object @compute_resource => :compute_resource
attributes :id, :name

node(:switch_hosts) { |_cr| @switch_hosts }
node(:endpoint_switches) { |_cr| @endpoint_switches }
