release: HIX 2.8 - Safer, simpler, better documented

This release marks a maturity milestone for HIX. After months of work
closing the security audit cycle, 2.8 is the first version we can
recommend for production without reservations.

What this release brings:

- Security by default. The full audit cycle is now closed. Everything
  that could be hardened has been hardened: authentication, sessions,
  CSRF, key management, access control. Critical findings are gone —
  and the few remaining items are documented and scoped.

- Route protection without the pain. You can now just say "I want an
  API", "I want a login-protected area" or "I want an admin panel" and
  HIX applies the right middleware combination automatically. No more
  pasting long middleware chains on every route: four names and done.

- More readable route declarations. Protected routes now read like a
  sentence instead of a list of parameters. Same result, less noise in
  your code and config files.

- Documentation up to date in three languages. The documentation site
  (Spanish, English and Italian) has been fully reviewed: corrected
  signatures, expanded middleware catalog, warnings where they matter.
  What you read in the docs is what the server does.

- Full compatibility. Upgrading from 2.7.x is just a version number
  bump. No migrations, no rewrites, no surprises.

HIX 2.8 is the release we had been waiting to publish: solid, clear,
and ready for others to use with confidence.

