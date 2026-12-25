# Compose rejects absent environment-backed secrets even when a local build
# needs neither a registry tag nor a pull policy.
export-env {
	$env.BAYT_IMAGE_TAG = ($env.BAYT_IMAGE_TAG? | default "")
	$env.BAYT_PULL_POLICY = ($env.BAYT_PULL_POLICY? | default "")
}

export use integrate.nu main
