// gen_process_compose.cue — every host process (an entrypoint not opted out
// with `host: false`) as one process in .bayt/process-compose.yaml, which
// process-compose runs from the project directory: `up <n>` keeps the stack
// running, `run <n>` exits with the process. Either starts what it waits on.
package bayt

import (
	"list"
	"strings"
)

#processComposeGen: {
	project:      #project
	depManifests: {[string]: _}
	let _project = project
	let _depManifests = depManifests
	#processComposeFrom
	_m: (#manifestGen & {project: _project, depManifests: _depManifests})
}

#processComposeFrom: {
	project:      #project
	depManifests: {[string]: _}
	// As in #taskfileFrom: "" resolves `bayt` on PATH.
	runtime: *"" | string

	_m: _
	let _project = project
	let _runtime = runtime

	_procs: {for n, t in _m.files if t.entrypoint != _|_ if t.entrypoint.host {(n): t}}

	let _rt = (_runtimeDir & {runtime: _runtime, depth: _m._depth}).out

	// bayt's own command, as argv, from a process's working_dir: a probe runs
	// there, below the project directory.
	_baytAt: {
		working_dir: *"" | string
		let _up = strings.Repeat("../", len([for x in strings.Split(working_dir, "/") if x != "" {x}]))
		out: [if _runtime != "" {["mise", "tool-stub", "\(_up)\(_rt)/nu.toml", "\(_up)\(_rt)/bayt.nu"]}, ["bayt"]][0]
	}

	// Every host port variable in the project, which a caller sets to move the
	// stack whichever process it starts. Each must be a distinct variable, and
	// every host process's port, movable or fixed, a distinct number when
	// launched, or two would share one; containers each have their own.
	let _all = (_hostProcPorts & {files: _m.files, identity: _project._portIdentity}).out
	let _vars = [for x in _all if x.var != _|_ {x}]
	_clashes: {
		for i, x in _vars for j, y in _vars if i < j if x.var == y.var {(x.who): error("\(x.who) and \(y.who) both map to \(x.var)")}
		for i, x in _all for j, y in _all if i < j if x.port == y.port {(x.who): error("\(x.who) and \(y.who) both default to port \(x.port)")}
	}

	let _pubs = [
		for n, t in _m.files if t.expose != _|_ for p, e in t.expose if e.publish != _|_ {
			let _var = (_publishVar & {target: n, name: p, port: e}).out
			let _port = (_hostDefault & {project: _project._portIdentity, target: n, name: p, port: e}).out
			var:      _var
			spelling: "${\(_var):-\(_port)}"
		},
	]
	_published: {for i, x in _pubs if len([for j, y in _pubs if j < i if y.var == x.var {y}]) == 0 {(x.var): x.spelling}}
	let _pubVars = [for v, _ in _published {v}]
	_withPublished: {
		in: string
		let _in = in
		_steps: [_in, for i, v in _pubVars {strings.Replace(_steps[i], "${\(v)}", _published[v], -1)}]
		out:    _steps[len(_pubVars)]
	}

	// What a probe needs to spell a target's own ports.
	_self: {
		t: _
		let _t = t
		out: {expose: [if _t.expose != _|_ {_t.expose}, {}][0], project: _project._portIdentity, target: _t.name}
	}

	// The host environment: the entrypoint's, overridden per key by
	// process-compose.env, plus each own port's variable.
	_hostEnv: {
		t: _
		let _t = t
		let _pcEnv = [if _t["process-compose"] != _|_ if _t["process-compose"].env != _|_ {_t["process-compose"].env}, {}][0]
		let _merged = {
			for k, v in _t.entrypoint.env if _pcEnv[k] == _|_ {(k): v}
			for k, v in _pcEnv {(k): v}
		}
		let _epEnv = {
			for k, v in _merged {
				(k): (_withPublished & {
					in: (#_renderEnvValue & {
						target:   _t
						files:    _m.files
						procs:    _procs
						identity: _project._portIdentity
						key:      k
						in:       v
					}).out
				}).out
			}
		}
		out: {
			if _t.expose != _|_ for p, e in _t.expose if e.env != _|_ if _epEnv[e.env] == _|_ {
				(e.env): (_hostPort & {project: _project._portIdentity, target: _t.name, name: p, port: e}).out
			}
			_epEnv
		}
	}

	// A healthcheck template's check on the host: the container's, on the
	// host's spelling of each own port.
	_templateProbe: {
		t: _
		let _h = t.healthcheck
		let _me = (_self & {"t": t}).out
		let _own = {
			port: string
			let _p = port
			out: (_ownPort & _me & {port: _p}).out
		}

		// Read through its template, so a check embedded from a bayt.json
		// written before a field was declared takes that field's default.
		let _http = healthcheck.#http & _h
		let _authHeader = [if _h.template == "http" if _http.authorization != null {
			let val = _http.authorization
			let auth = [if strings.Contains(val, " ") {val}, "Bearer \(val)"][0]
			"Authorization: \(auth)"
		}]
		let _allHeaders = list.Concat([_authHeader, [if _h.template == "http" for h in _http.headers {h}]])
		let _headerFlags = strings.Join([for h in _allHeaders {"-H \"\(h)\""}], " ")
		let _httpArgs = [if len(_headerFlags) > 0 {"\(_headerFlags) "}, ""][0]
		let _httpURL = [
			if _h.template == "http" if _http.port != _|_ {
				"\(_http.scheme)://\(_http.host):\((_own & {port: "\(_http.port)"}).out)\(_http.path)"
			},
			if _h.template == "http" {_http.url},
			"",
		][0]
		out: {
			if _h.template == "http200" {
				let h = healthcheck.#http200 & _h
				http_get: {
					scheme:      h.scheme
					host:        h.host
					port:        (_own & {port: "\(h.port)"}).out
					path:        h.path
					status_code: 200
					if len(h.headers) > 0 {headers: h.headers}
				}
			}
			if _h.template != "http200" {
				exec: command: [
					if _h.template == "http" {"\(_microcheckHost) httpcheck \(_httpArgs)\(_httpURL)"},
					if _h.template == "tcp" {"\(_microcheckHost) portcheck --port \((_own & {port: "\(_h.port)"}).out)"},
					if _h.template == "postgres" {"pg_isready -h \(_h.host) -p \((_own & {port: "\(_h.port)"}).out) -d \(_h.db) -U \(_h.user)"},
					if _h.template == "redis" {"redis-cli -p \((_own & {port: "6379"}).out) ping | grep PONG"},
					"env OLLAMA_HOST=127.0.0.1:\((_own & {port: "11434"}).out) ollama list | grep -q \(_h.model)",
				][0]
			}
			(_probeTiming & {healthcheck: _h}).out
		}
	}

	// A host command runs under the target's toolchain, probes included, except
	// microcheck, which bayt runs from its own stubs.
	_activated: {
		activate: string
		bayt:     [...string]
		probe:    _
		let _activate = activate
		let _bayt = bayt
		let _probe = probe
		out: {
			for k, v in _probe if k != "exec" {(k): v}
			if _probe.exec != _|_ {
				let _cmd = _probe.exec.command
				exec: {
					for k, v in _probe.exec if k != "command" {(k): v}
					command: [
						if strings.HasPrefix(_cmd, _microcheckHost) {"\(strings.Join(_bayt, " ")) microcheck\(strings.TrimPrefix(_cmd, _microcheckHost))"},
						if len(_activate) > 0 {"\(_activate) \(_cmd)"},
						_cmd,
					][0]
				}
			}
		}
	}

	// Each process's readiness probe before activation, or null. The
	// process-compose block's own readiness_probe overrides the template's
	// per field.
	_probes: {
		for n, t in _procs {
			let _pc = [if t["process-compose"] != _|_ {t["process-compose"]}, {}][0]
			let _base = [
				if t.healthcheck.template != _|_ {(_templateProbe & {"t": t}).out},
				null,
			][0]
			(n): [
				if _base != null && _pc.readiness_probe != _|_ {
					let over = _pc.readiness_probe
					for k, v in _base if k != "exec" && k != "http_get" if over[k] == _|_ {(k): v}
					for k, v in over if k != "exec" && k != "http_get" {(k): v}
					if over.exec != _|_ && over.http_get != _|_ {_kind: error("a readiness probe chooses exec or http_get, not both")}
					for kind in ["exec", "http_get"] {
						if over[kind] != _|_ {
							(kind): {
								if _base[kind] != _|_ {for k, v in _base[kind] if over[kind][k] == _|_ {(k): v}}
								for k, v in over[kind] {(k): v}
							}
						}
						if over.exec == _|_ && over.http_get == _|_ if _base[kind] != _|_ {(kind): _base[kind]}
					}
				},
				if _base != null {_base},
				if _pc.readiness_probe != _|_ {_pc.readiness_probe},
				null,
			][0]
		}
	}

	// Every exec probe, including liveness, waits for its checker to be installed.
	_checker: {
		for n, p in _probes {
			let pc = [if _procs[n]["process-compose"] != _|_ {_procs[n]["process-compose"]}, {}][0]
			let commands = [
				if p != null if p.exec != _|_ {p.exec.command},
				if pc.liveness_probe != _|_ if pc.liveness_probe.exec != _|_ {pc.liveness_probe.exec.command},
			]
			let names = {for c in commands if strings.HasPrefix(c, "\(_microcheckHost) ") {(strings.Split(strings.TrimPrefix(c, "\(_microcheckHost) "), " ")[0]): true}}
			(n): list.SortStrings([for c, _ in names {c}])
		}
	}

	// Watch projections for .bayt/process-compose.watch.yaml, kept separate
	// from `file` so launch@host (non-watch), integrate@host, and
	// release@docker never inherit dev watchers or exit_on_skipped: false.
	_escapePC: {
		in:  string
		out: strings.Replace(strings.Replace(in, "\\", "\\\\", -1), "$", "$$", -1)
	}
	_afterOf: {
		for n, t in _procs {
			let _pc = [if t["process-compose"] != _|_ {t["process-compose"]}, {}][0]
			(n): {
				t.entrypoint.after
				if _pc.after != _|_ {_pc.after}
			}
		}
	}
	_watchExcludes: {
		for n, t in _procs {
			let _outs = [if t.outs != _|_ if t.outs.globs != _|_ {t.outs.globs}, []][0]
			(n): (_uniqStrings & {in: list.Concat([[".bayt/**", ".task/**", ".git/**", "**/node_modules/**"], _outs])}).out
		}
	}
	_hmrPC: {
		for n, t in _procs if t.hmr != _|_ {
			(n): #hmrProcessCompose & {
				hmr:      t.hmr
				hasBuild: t.taskfile != _|_
				exclude:  _watchExcludes[n]
			}
		}
	}
	_rebaseWatchPaths: {
		working_dir: *"" | string
		paths:       [...#watchPath]
		let _up = strings.Repeat("../", len([for x in strings.Split(working_dir, "/") if x != "" {x}]))
		let _upNoSlash = strings.TrimSuffix(_up, "/")
		out: [for wp in paths {
			#watchPath & {
				path: [
					if _up == "" || strings.HasPrefix(wp.path, "/") {wp.path},
					if wp.path == "." || wp.path == "./" {_upNoSlash},
					"\(_up)\(strings.TrimPrefix(wp.path, "./"))",
				][0]
				if wp.include != _|_ {include: wp.include}
				if wp.exclude != _|_ {exclude: wp.exclude}
			}
		}]
	}
	_svcWatch: {
		for n, t in _procs {
			let _pc = [if t["process-compose"] != _|_ {t["process-compose"]}, {}][0]
			let _hmrRaw = [if _hmrPC[n] != _|_ {_hmrPC[n].restartPaths}, []][0]
			let _hmrPaths = (_rebaseWatchPaths & {
				if _pc.working_dir != _|_ {working_dir: _pc.working_dir}
				paths: _hmrRaw
			}).out
			let _explicitPaths = [if _pc.watch != _|_ {_pc.watch.paths}, []][0]
			let _paths = list.Concat([_hmrPaths, _explicitPaths])
			if len(_paths) > 0 {
				(n): #watchConfig & {
					paths:    _paths
					debounce: [if _pc.watch != _|_ if _pc.watch.debounce != _|_ {_pc.watch.debounce}, "300ms"][0]
					if _pc.watch != _|_ if _pc.watch.cascade != _|_ {cascade: _pc.watch.cascade}
				}
			}
		}
	}
	_buildWatch: {
		for n, _ in _procs if _hmrPC[n] != _|_ if len(_hmrPC[n].rebuildPaths) > 0 {
			(n): #watchConfig & {
				paths:    _hmrPC[n].rebuildPaths
				debounce: "300ms"
				cascade:  true
			}
		}
	}
	_execHelpers: {
		for n, t in _procs if _hmrPC[n] != _|_ for cat, rule in _hmrPC[n].execRules {
			let _pc = [if t["process-compose"] != _|_ {t["process-compose"]}, {}][0]
			let _act = [if _pc.activate != _|_ {_pc.activate}, t.activate][0]
			let _actTokens = [for tk in strings.Split(_act, " ") if tk != "" {tk}]
			let _env = (_hostEnv & {"t": t}).out
			"\(n):watch:\(cat)": {
				entrypoint: [for a in list.Concat([_actTokens, rule.command]) {(_escapePC & {in: a}).out}]
				if len(_env) > 0 {
					environment: [for k in list.SortStrings([for k, _ in _env {k}]) {"\(k)=\(strings.Replace(_env[k], "\\", "\\\\", -1))"}]
				}
				depends_on: (n): condition: [if _probes[n] != null {"process_healthy"}, "process_started"][0]
				availability: {
					restart:         "no"
					exit_on_skipped: false
				}
				watch: #watchConfig & {
					paths: (_rebaseWatchPaths & {
						if _pc.working_dir != _|_ {working_dir: _pc.working_dir}
						paths: rule.paths
					}).out
					debounce: "300ms"
				}
				if _pc.working_dir != _|_ {working_dir: _pc.working_dir}
			}
		}
	}
	_cascadeSeed: {
		for n, _ in _procs if _buildWatch[n] != _|_ || len([for k, _ in _afterOf[n] if _svcWatch[k] != _|_ if [if _svcWatch[k].cascade != _|_ {_svcWatch[k].cascade}, false][0] {k}]) > 0 {
			(n): true
		}
	}
	_cStep: [
		_cascadeSeed,
		for i in list.Range(0, len(_procs), 1) {
			{for n, _ in _procs if _cStep[i][n] != _|_ || len([for k, _ in _afterOf[n] if _cStep[i][k] != _|_ {k}]) > 0 {(n): true}}
		},
	]
	_cascadeAffected: _cStep[len(_procs)]
	_hasWatch:        len(_svcWatch) > 0 || len(_buildWatch) > 0 || len(_execHelpers) > 0

	_renderProcesses: {
		_watch: bool
		processes: {
			_clashes

			// A target's build is the task a dependent reaches, run once before
			// its process starts.
			for n, t in _procs if t.taskfile != _|_ {
				"\(n):build": {
					entrypoint: ["task", "-t", ".bayt/Taskfile.yml", "bayt:\(n)"]
					if _watch && _buildWatch[n] != _|_ {watch: _buildWatch[n]}
				}
			}
			for c in list.SortStrings(list.Concat([for _, cs in _checker {cs}])) {
				"bayt:\(c)": entrypoint: list.Concat([(_baytAt & {}).out, ["microcheck", c, "--help"]])
			}
			if _watch {
				_execHelpers
			}

			for n, t in _procs {
				let _e = t.entrypoint
				let _pc = [if t["process-compose"] != _|_ {t["process-compose"]}, {}][0]
				let _act = [if _pc.activate != _|_ {_pc.activate}, t.activate][0]
				let _bayt = (_baytAt & {if _pc.working_dir != _|_ {working_dir: _pc.working_dir}}).out
				let _after = _afterOf[n]
				if !_watch {
					if _e.windows != _|_ || _e.linux != _|_ || _e.darwin != _|_ {
						(n): error("\(n): process-compose has no OS selection; the entrypoint cannot carry windows/linux/darwin variants")
					}
					for k, _ in _after if _procs[k] == _|_ {
						(n): error("\(n): waits on \(k), which does not run on the host")
					}
					// process-compose waits forever for health a process has no probe
					// to report.
					for k, c in _after if c == "healthy" if _procs[k] != _|_ if _probes[k] == null {
						(n): error("\(n): waits for \(k) to be healthy, but \(k) has no readiness probe")
					}
				}
				(n): {
					// process-compose expands `${VAR}` at load, from the launcher's
					// environment, and reads `$$` as `$` and `\\` as `\`. Every `$`
					// doubled reaches the process's own shell as written, and every `\`
					// doubled reaches its argv and environment intact.
					entrypoint: [for a in (_argv & {do: _e.do, shell: _e.shell, activate: _act}).out {(_escapePC & {in: a}).out}]
					let _env = (_hostEnv & {"t": t}).out
					if len(_env) > 0 {
						environment: [for k in list.SortStrings([for k, _ in _env {k}]) {"\(k)=\(strings.Replace(_env[k], "\\", "\\\\", -1))"}]
					}
					let _waits = {
						for k, c in _after {(k): condition: _processCondition[c]}
						if t.taskfile != _|_ {"\(n):build": condition: "process_completed_successfully"}
						for c in _checker[n] {"bayt:\(c)": condition: "process_completed_successfully"}
						if _watch && n == "launch" for h, _ in _execHelpers if !strings.HasPrefix(h, "launch:") {(h): condition: "process_completed_successfully"}
					}
					if len(_waits) > 0 {depends_on: _waits}

					// A process skipped because what it waits on died otherwise
					// counts as success, and the stack's check would pass.
					availability: {
						if _watch {
							if _cascadeAffected[n] != _|_ {exit_on_skipped: false}
							if _cascadeAffected[n] == _|_ {exit_on_skipped: true}
							if _pc.availability != _|_ {for ak, av in _pc.availability if ak != "exit_on_skipped" {(ak): av}}
						}
						if !_watch {
							exit_on_skipped: true
							if _pc.availability != _|_ {_pc.availability}
						}
					}
					if _watch && _svcWatch[n] != _|_ {watch: _svcWatch[n]}
					if _probes[n] != null {
						readiness_probe: (_activated & {activate: _act, bayt: _bayt, probe: _probes[n]}).out
					}
					if _pc.liveness_probe != _|_ {
						liveness_probe: (_activated & {activate: _act, bayt: _bayt, probe: _pc.liveness_probe}).out
					}
					// A failed probe stops monitoring before termination. Bound shutdown
					// so a service ignoring SIGTERM cannot strand healthy dependents.
					if _probes[n] != null || _pc.liveness_probe != _|_ {
						shutdown: timeout_seconds: *10 | int
					}
					if _pc.shutdown != _|_ {shutdown: _pc.shutdown}
					if _pc.working_dir != _|_ {working_dir: _pc.working_dir}
				}
			}
		}
	}

	// Standalone watch file: process-compose cannot flip exit_on_skipped: true
	// to false via an overlay -f file.
	watchFile: {
		version: "0.5"
		if !_hasWatch {
			processes: {}
		}
		if _hasWatch {
			ordered_shutdown: true
			processes:        (_renderProcesses & {_watch: true}).processes
		}
	}

	file: {
		version: "0.5"
		// Dependents stop before what they wait on, as they started after it.
		ordered_shutdown: true
		processes:        (_renderProcesses & {_watch: false}).processes
	}
}
