# Foreman Middleware & Per-Worker Setting Cache

## Why `Setting[...]` can be stale in Rack middleware

Foreman stores `Setting` definitions and cached database values per Puma worker in `Foreman.settings` (`SettingRegistry`). Core refreshes that cache in two places:

1. Once at process boot (`config/initializers/foreman.rb`).
2. Before controller actions via `ApplicationShared#load_settings` (`Foreman.settings.load_values`).

Rack middleware — notably `ActionDispatch::SSL` (which invokes `Foreman::ForceSsl#allows_http?`) — runs **before** any controller `before_action`.

When an administrator updates a setting through the UI or REST API:

- Only the Puma worker that handled the `PUT` refreshes its in-memory `Foreman.settings`.
- Other Puma workers keep the previous cached value until a controller request happens to hit them.
- Any middleware hook reading `Setting[...]` without refreshing will return inconsistent results across workers (for example, returning `301` on plain-HTTP `/bootdisk-pull/<nonce>.iso` after enabling HTTP pull, or continuing to allow HTTP after switching back to HTTPS).

## Pattern to follow

In any Rack-level extension (such as `ForemanHyperv::ForceSslExtension`):

1. Gate on the narrowest possible path check first so unrelated Foreman requests pay zero database overhead.
2. Immediately after the path matches, call:

```ruby
Foreman.settings.load_values if defined?(Foreman) && Foreman.respond_to?(:settings) && Foreman.settings.respond_to?(:load_values)
```

`load_values` issues a single incremental query (`WHERE updated_at >= @values_loaded_at`) and keeps all Puma workers consistent for both opt-in and revocation.
