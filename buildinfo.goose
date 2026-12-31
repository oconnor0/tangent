// Build version text. build.sh / build.ps1 replace this file during a build
// with the git-derived version and restore it afterwards; "dev" is the
// checked-in fallback for direct `goose run` / `goose build` invocations.
namespace buildinfo;

let TAG = "";
let COMMIT = "dev";
let VERSION = "dev";
