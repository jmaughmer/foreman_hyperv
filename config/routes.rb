# frozen_string_literal: true

# Plugin routes: core-namespaced compute_resource member route and the boot-disk
# pull endpoint, whose format: false keeps the dot inside the nonce segment.
Rails.application.routes.draw do
  namespace :api, defaults: { format: 'json' } do
    scope '(:apiv)', module: :v2, defaults: { apiv: 'v2' }, apiv: /v1|v2/,
                     constraints: ApiConstraints.new(version: 2, default: true) do
      resources :compute_resources, only: [] do
        member do
          get :switch_hosts
          get :scvmm_fabric
          get 'available_virtual_machines/:vm_id/console', action: :console_vm, vm_id: %r{[^/]+}
        end
      end
    end
  end

  get 'bootdisk-pull/:nonce',
      to: 'foreman_hyperv/bootdisk_pulls#show',
      constraints: { nonce: /[0-9a-f]{32}\.iso/ },
      format: false,
      as: :bootdisk_pull

  scope 'compute_resources/:compute_resource_id/vms/:id' do
    post 'checkpoints', to: 'foreman_hyperv/checkpoints#create', as: :create_vm_checkpoint
    post 'checkpoints/:checkpoint_id/revert', to: 'foreman_hyperv/checkpoints#revert', as: :revert_vm_checkpoint
    delete 'checkpoints/:checkpoint_id', to: 'foreman_hyperv/checkpoints#destroy', as: :remove_vm_checkpoint
    post 'migrate', to: 'foreman_hyperv/migrations#create', as: :migrate_vm
    post 'dvd/attach', to: 'foreman_hyperv/dvd_drives#attach', as: :attach_vm_dvd
    delete 'dvd/eject', to: 'foreman_hyperv/dvd_drives#eject', as: :eject_vm_dvd
  end
end
