# Synthetic platform-direction test fixture

The v68-to-v69 migration imports the platform-direction dataset from
`ext/dbdb/s`. The Docker integration test stack mounts this small synthetic
fixture in its place so that the real migration can run without fetching the
external submodule. The values for the test station are invented, not real
platform information. Never mount or copy this fixture into production.
