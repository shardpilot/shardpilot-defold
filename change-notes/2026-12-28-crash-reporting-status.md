# Crash reporting status

Document the crash singleton before the first session and the optional
`crash_reporting` property on session starts. Link to the configuration
and crash guides. Keep the check asynchronous, scoped to the current
configuration and gated by the existing crash setting. Cover expiry,
offline launches and late callbacks on each supported Lua runtime.
