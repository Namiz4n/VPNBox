# shellcheck shell=bash
# Standalone bundle entry point. build.sh replaces @@MODULE@@ with the
# module name, producing dist/<module>.sh (lib + that one module + this).
if [ "${VPNBOX_TEST_NO_DISPATCH:-0}" != "1" ]; then
  # shellcheck disable=SC2050
  if [ "@@MODULE@@" = "telegram" ]; then
    tg_dispatch "$@"
  else
    module_dispatch "@@MODULE@@" "$@"
  fi
fi
