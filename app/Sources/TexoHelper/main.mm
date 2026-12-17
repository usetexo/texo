// Chromium subprocesses (renderer, GPU, network, etc.).
//
// Chromium uses multiple processes, including a renderer for each tab and a GPU process.
// They all run this executable, with `--type=` selecting the role. macOS requires
// separate app bundles (`Texo Helper.app`, `Texo Helper (GPU).app`, etc.).
// tool/build-app.sh copies this binary into all five bundles.
//
// Load the framework and hand control to CEF.
#include "include/cef_app.h"
#include "include/cef_sandbox_mac.h"
#include "include/wrapper/cef_library_loader.h"

int main(int argc, char* argv[]) {
  // Load the sandbox before the Chromium framework. Never run an unsandboxed helper if setup fails.
  CefScopedSandboxContext sandbox_context;
  if (!sandbox_context.Initialize(argc, argv)) {
    return 1;
  }
  // Locate the framework relative to the bundle. Helper.app/Contents/MacOS/../../.. resolves to Frameworks/.
  CefScopedLibraryLoader loader;
  if (!loader.LoadInHelper()) {
    return 1;
  }
  CefMainArgs args(argc, argv);
  return CefExecuteProcess(args, nullptr, nullptr);
}
