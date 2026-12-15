// C bridge to the mustr library. See ffi/src/lib.rs for the request shapes.
#pragma once

// Runs one JSON request against the data root `root` and returns a JSON reply:
// {"ok": …} or {"error": "message"}. Thread-safe; does file and git I/O, so keep
// it off the main thread. Free the reply with mustr_free.
char *mustr_call(const char *root, const char *request);

void mustr_free(char *reply);
