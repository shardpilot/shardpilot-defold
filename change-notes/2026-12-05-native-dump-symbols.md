# Match native Windows dumps to release symbols

## README.md

Link the Windows symbol publishing instructions in the crash guide. A bundled executable can use its exact PDB identity from the scoped capture-time snapshot.

## AGENTS.md

Keep the Windows executable and debug ID bound to the crashed session. Preserve the existing snapshot bytes and ownership of field 26 when the extra option is absent.
