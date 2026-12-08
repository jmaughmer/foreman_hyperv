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
        end
      end
    end
  end

  get 'bootdisk-pull/:nonce',
      to: 'foreman_hyperv/bootdisk_pulls#show',
      constraints: { nonce: /[0-9a-f]{32}\.iso/ },
      format: false,
      as: :bootdisk_pull
end
