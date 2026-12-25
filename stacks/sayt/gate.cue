package sayt

#Modules: {
	let stack = "mise:github:bonisoft3/bayt//stacks/sayt"
	task:     "\(stack)/bayt-task.nu"
	generate: "\(stack)/auto-bayt.nu"
	saytDir:  "(^mise where github:bonisoft3/sayt | str trim)"
	libs:     "([\(saytDir) (^mise where github:bonisoft3/bayt | str trim | path join stacks sayt)] | str join (char record_sep))"
}

#Unit: {
	files?:   [...string]
	target?:  string
	srcs?:    [...string]
	exclude?: [...string]
	deps?:    bool
	outputs?: [...string]
	seeded?:  bool
	env?:     [...string]
}

gate: {
	targets: {[string]: _}
	let _targets = targets
	files: "say.yaml": say: {
		for verb in ["build", "lint", "generate", "test"]
		if _targets[verb] != _|_
		let target = _targets[verb]
		if target != null if target.taskfile != _|_ {
			let refresh = [if verb != "generate" if _targets.generate != _|_ if _targets.generate != null if _targets.generate.taskfile != _|_ {" --generate"}, ""][0]
			let command = "bayt-task \(verb)\(refresh)"
			(verb): rulemap: {
				if verb == "lint" || verb == "generate" {"auto-cue": null}
				if verb == "generate" {"auto-bayt": null, "auto-gomplate": null}
				builtin: {stop: true, cmds: [{use: #Modules.task, do: command}]}
			}
		}
	}
}
