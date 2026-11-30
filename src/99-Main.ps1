# --- ENTRY POINT ---
# Runs the tool only when the script is executed, not when it is dot-sourced (tests).
# In the dev loader this part is itself dot-sourced, so the loader passes its own invocation name.
$__rdsInvocation = if ($script:RdsEntryInvocation) { $script:RdsEntryInvocation } else { $MyInvocation.InvocationName }
if ($__rdsInvocation -ne '.') { Start-RdsMain }
