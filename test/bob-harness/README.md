# bob-build harness

The CI `bob-build` job packages the working tree, serves its ZIP on a
kernel-assigned loopback port, and writes the bound URL into a private copy
of this consumer project. Bob resolves and compiles the library, then bundles
an x86-64 Linux release executable. The native smoke fetches Remote Config
and confirms that the SDK reads the expected fresh value.

Run the CI command from the repository root on x86-64 Linux. Install OpenJDK
25, Python 3, `curl`, `zip`, `unzip`, and `sha256sum`. The runtime needs Xvfb,
`xauth`, OpenAL, and OpenGL with software rendering. On Ubuntu, the Xvfb,
`xauth`, and `libopenal1` packages provide the virtual display and audio library.

```bash
LIBGL_ALWAYS_SOFTWARE=1 ALSOFT_DRIVERS=null xvfb-run -a ./scripts/ci_bob_build.sh
```
