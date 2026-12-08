# frozen_string_literal: true

# The SCVMM fabric: the batched read's 15 sections, each decoding to its empty
# shape when the answer omits it (fog's slice_fabric), keyed under :fabric. The
# controller reaches this template only for an SCVMM-mode resource — a non-
# Hyper-V or direct-mode resource is answered 422 before any render.
object @compute_resource => :compute_resource
attributes :id, :name

node(:fabric) { |_cr| @scvmm_fabric }
