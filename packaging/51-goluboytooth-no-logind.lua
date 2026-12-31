-- The hub has no active seat session after a headless reboot: logind reports the
-- seat state as "lingering", so WirePlumber 0.4 with-logind=true never creates
-- its BlueZ monitor, registers no A2DP MediaEndpoint, and BlueZ's profile connect
-- fails with "Protocol not available". Disable the logind gate so the BlueZ
-- monitor and its A2DP endpoints always run.
bluez_monitor.properties["with-logind"] = false
