using Test
using Logging
# Load Kip from the project source
pushfirst!(LOAD_PATH, joinpath(@__DIR__, ".."))
using Kip

const fixtures = joinpath(@__DIR__, "fixtures")

@testset "Kip.compile" begin
  @testset "returns the input path (main file not compiled)" begin
    entry = joinpath(fixtures, "has_dep.jl")
    result = Kip.compile(entry)
    @test result == realpath(entry)
  end

  @testset "consistent across runs" begin
    entry = joinpath(fixtures, "has_dep.jl")
    @test Kip.compile(entry) == Kip.compile(entry)
  end

  @testset "deps are compiled into PWD-based output dir" begin
    entry = joinpath(fixtures, "has_dep.jl")
    Kip.compile(entry)
    pwd_hash = bytes2hex(Kip.SHA.sha256(Vector{UInt8}(Kip.initial_pwd)))[1:16]
    output_dir = joinpath(Kip.cache, pwd_hash)
    subdirs = filter(isdir, map(d -> joinpath(output_dir, d), readdir(output_dir)))
    @test !isempty(subdirs)
    @test any(subdirs) do d
      isdir(joinpath(d, "src")) && isfile(joinpath(d, "Project.toml"))
    end
  end

  @testset "main file is not in output dir" begin
    entry = joinpath(fixtures, "has_dep.jl")
    Kip.compile(entry)
    pwd_hash = bytes2hex(Kip.SHA.sha256(Vector{UInt8}(Kip.initial_pwd)))[1:16]
    output_dir = joinpath(Kip.cache, pwd_hash)
    entry_hash = Kip.cache_key(realpath(entry))
    @test !isdir(joinpath(output_dir, entry_hash))
  end

  @testset "load_module works without explicit name" begin
    path, _ = Kip.complete(joinpath(fixtures, "simple.jl"))
    mod = Kip.load_module(realpath(path))
    @test isdefined(mod, :greet)
  end

  @testset "@use PkgName installs and loads stdlib packages" begin
    # Dates is a stdlib, so no download needed
    mod = Kip.load_module(realpath(joinpath(fixtures, "uses_pkg.jl")))
    @test isdefined(mod, :today_str)
    @test mod.today_str() isa String
  end

  @testset "@use PkgName installs and loads 3rd party packages" begin
    mod = Kip.load_module(realpath(joinpath(fixtures, "uses_3rd_party.jl")))
    @test isdefined(mod, :to_json)
    @test mod.to_json(Dict("a" => 1)) isa String
  end

  @testset "transitive 3rd party package deps emit Base.require in wrapper" begin
    # Verify that a module using a 3rd party package gets a Base.require line
    # in its wrapper so the compilecache subprocess can find the package
    path = realpath(joinpath(fixtures, "dep_uses_pkg.jl"))
    source = read(path, String)
    hash = Kip.source_hash(source)
    name = Kip.valid_identifier(replace(Kip.pkgname(path), r"[^\w]" => "_") * "_" * hash[1:3])
    pkg_dir = joinpath(Kip.cache, hash)
    # Clean any existing cache so create_cache_package runs fresh
    rm(pkg_dir, recursive=true, force=true)
    Kip.create_cache_package(path, hash, name, source)
    wrapper_path = joinpath(pkg_dir, "src", "$name.jl")
    @test isfile(wrapper_path)
    wrapper = read(wrapper_path, String)
    @test occursin("Base.require(Base.PkgId(Base.UUID(", wrapper)
    @test occursin("JSON3", wrapper)
    # No Manifest.toml should be generated
    @test !isfile(joinpath(pkg_dir, "Manifest.toml"))
  end

  @testset "dep with transitive 3rd party package loads correctly" begin
    # End-to-end test: loading a module whose Kip dep uses a 3rd party package
    path = realpath(joinpath(fixtures, "has_dep_with_pkg.jl"))
    delete!(Kip.modules, path)
    mod = Kip.load_module(path)
    @test isdefined(mod, :show_json)
    @test Base.invokelatest(mod.show_json, Dict("a" => 1)) isa String
  end

  @testset "dep with uninstalled Julia package still loads (via fallback)" begin
    # When a Kip dep uses a Julia package not in the active manifest,
    # compilation falls back to include, the @use macro installs it,
    # and the dep chain still works. This tests that:
    # 1. Uninstalled packages don't break wrapper generation
    # 2. LOAD_PATH cleanup doesn't cause cascade failures
    path = realpath(joinpath(fixtures, "has_dep_with_missing_pkg.jl"))
    delete!(Kip.modules, path)
    # Also clear the dep so it's loaded fresh
    dep_path = realpath(joinpath(fixtures, "dep_uses_missing_pkg.jl"))
    delete!(Kip.modules, dep_path)
    mod = Kip.load_module(path)
    @test isdefined(mod, :show_value)
  end

  @testset "3-level file dep chain compiles successfully" begin
    path = realpath(joinpath(fixtures, "dep_level1.jl"))
    delete!(Kip.modules, path)
    delete!(Kip.modules, realpath(joinpath(fixtures, "dep_level2.jl")))
    delete!(Kip.modules, realpath(joinpath(fixtures, "dep_level3.jl")))
    mod = Kip.load_module(path)
    @test isdefined(mod, :dodecatuple)
    @test Base.invokelatest(mod.dodecatuple, 1) == 12
  end

  @testset "installed() checks initial_pwd Project.toml" begin
    # stdlib packages are always installed
    @test Kip.installed("Dates")
    # nonexistent packages are not
    @test !Kip.installed("NonExistentPkg_xyz_12345")
  end
end

@testset "__precompile__(false) in user modules" begin
  @testset "module with __precompile__(false) loads without .ji cache" begin
    path = realpath(joinpath(fixtures, "no_precompile.jl"))
    delete!(Kip.modules, path)  # ensure fresh load
    mod = Kip.load_module(path)
    @test mod isa Module
    @test isdefined(mod, :computed_at_load)
    # Should not have produced a .ji file since precompilation is disabled
    (; pkg_id) = Kip.cache_identity(path)
    cache_dir = Base.compilecache_dir(pkg_id)
    has_ji = isdir(cache_dir) && any(f -> endswith(f, ".ji"), readdir(cache_dir))
    @test !has_ji
  end

  @testset "module with __precompile__(false) reloads fresh each time" begin
    path = realpath(joinpath(fixtures, "no_precompile.jl"))
    delete!(Kip.modules, path)
    mod1 = Kip.load_module(path)
    val1 = mod1.computed_at_load
    delete!(Kip.modules, path)
    mod2 = Kip.load_module(path)
    val2 = mod2.computed_at_load
    # Each load should produce a new random value (not cached)
    @test val1 != val2
  end

  @testset "opting out of precompilation does not emit a cache-failure warning" begin
    # compilecache *returns* a Core.PrecompilableError (rather than throwing) when
    # the precompile subprocess exits 125 for a module that opts out. Kip must
    # recognise that return value and fall back to include quietly — not crash
    # destructuring it into (ji_path, ocache_path), which surfaces a confusing
    # "Cache compilation failed ... MethodError: iterate(::Core.PrecompilableError)".
    path = realpath(joinpath(fixtures, "no_precompile.jl"))
    delete!(Kip.modules, path)
    # Clear any marker from earlier runs so this exercises the first-load path too.
    hash = Kip.cache_key(path)
    rm(joinpath(Kip.cache, hash, ".noprecompile"), force=true)
    logger = Test.TestLogger(min_level=Logging.Debug)
    mod = Logging.with_logger(logger) do
      Kip.load_module(path)
    end
    @test mod isa Module
    @test isdefined(mod, :computed_at_load)
    # Render each record fully (message + kwargs) — the exception detail rides in
    # the `exception=` kwarg, not the message.
    records = [string(r.message) * " " * string(r.kwargs) for r in logger.logs]
    @test !any(r -> occursin("Cache compilation failed", r), records)
    @test !any(r -> occursin("iterate(::Core.PrecompilableError)", r), records)
  end
end

@testset "Kip source is not mistaken for a precompile opt-out" begin
  # Julia 1.13+ scans the package's main source with this regex and, on a match,
  # skips writing a cache and logs Info on every `using Kip`. Comments count —
  # the heuristic is a raw text search, not a parse.
  src = read(joinpath(@__DIR__, "..", "src", "Kip.jl"), String)
  @test !occursin(r"\b__precompile__\(\s*false\s*\)", src)
end

@testset "__init__() in user modules" begin
  @testset "__init__ is called when module is loaded" begin
    path = realpath(joinpath(fixtures, "has_init.jl"))
    delete!(Kip.modules, path)
    mod = Kip.load_module(path)
    @test mod isa Module
    @test isdefined(mod, :initialized)
    @test mod.initialized[] == true
  end
end

@testset "@use inside __init__ resolves relative paths" begin
  path = realpath(joinpath(fixtures, "init_uses_dep.jl"))
  delete!(Kip.modules, path)
  mod = Kip.load_module(path)
  @test mod.initialized[] == true
  @test mod.dep_result[] == 42
end

@testset "__init__() called when precompilation fails" begin
  @testset "__init__ runs on fallback include path" begin
    path = realpath(joinpath(fixtures, "bad_module_with_init.jl"))
    delete!(Kip.modules, path)
    mod = Kip.load_module(path)
    @test mod isa Module
    @test isdefined(mod, :initialized)
    @test mod.initialized[] == true
  end
end

@testset "load_module identity cache" begin
  @testset "returns the same object (===) on repeated calls" begin
    path = joinpath(fixtures, "simple.jl")
    delete!(Kip.modules, realpath(path))
    a = Kip.load_module(path)
    b = Kip.load_module(path)
    @test a === b
  end

  @testset "normalizes different paths to the same module" begin
    path1 = joinpath(fixtures, "simple.jl")
    path2 = joinpath(fixtures, ".", "simple.jl")
    delete!(Kip.modules, realpath(path1))
    a = Kip.load_module(path1)
    b = Kip.load_module(path2)
    @test a === b
  end
end

@testset "recompilation on source change" begin
  @testset "edited module produces new .ji and new values" begin
    # Write v1 of a temp module
    path = joinpath(fixtures, "mutable_mod.jl")
    write(path, "value() = 1\n")
    try
      rpath = realpath(path)
      delete!(Kip.modules, rpath)
      mod1 = Kip.load_module(rpath)
      @test Base.invokelatest(mod1.value) == 1

      # Grab the .ji path for v1
      (; hash, pkg_id) = Kip.cache_identity(rpath)
      hash1, pkg_id1 = hash, pkg_id
      cache_dir1 = Base.compilecache_dir(pkg_id1)
      @test isdir(cache_dir1)
      @test any(f -> endswith(f, ".ji"), readdir(cache_dir1))

      # Edit the file — new content means new hash, so a fresh compile
      write(path, "value() = 2\n")
      delete!(Kip.modules, rpath)
      mod2 = Kip.load_module(rpath)
      @test Base.invokelatest(mod2.value) == 2
      @test mod2 !== mod1

      # The new version should have its own .ji under a different hash
      (; hash, pkg_id) = Kip.cache_identity(rpath)
      hash2, pkg_id2 = hash, pkg_id
      @test hash1 != hash2
      cache_dir2 = Base.compilecache_dir(pkg_id2)
      @test isdir(cache_dir2)
      @test any(f -> endswith(f, ".ji"), readdir(cache_dir2))
    finally
      rm(path, force=true)
    end
  end
end

@testset "project switching with shared nested deps" begin
  kip_root = dirname(@__DIR__)
  julia = joinpath(Sys.BINDIR, Base.julia_exename())

  # Run the full test in a subprocess to avoid stale state from the test process.
  # The subprocess creates temp dirs, loads project A, modifies shared deps,
  # loads project B, and verifies project B uses the new versions.
  script = """
  pushfirst!(LOAD_PATH, $(repr(kip_root)))
  using Kip

  tmp = mktempdir()
  shared = joinpath(tmp, "shared")
  proj_a = joinpath(tmp, "project_a")
  proj_b = joinpath(tmp, "project_b")
  mkpath(shared); mkpath(proj_a); mkpath(proj_b)

  # V1 of shared deps
  write(joinpath(shared, "leaf.jl"), "greet() = \\"hello\\"\\n")
  write(joinpath(shared, "middle.jl"), "@use \\"./leaf.jl\\" greet\\nelaborate() = greet() * \\" world\\"\\n")
  write(joinpath(proj_a, "entry.jl"), "@use \\"../shared/middle.jl\\" elaborate\\nfrom_a() = elaborate() * \\" from A\\"\\n")
  write(joinpath(proj_b, "entry.jl"), "@use \\"../shared/middle.jl\\" elaborate\\nfrom_b() = elaborate() * \\" from B\\"\\n")

  # Load project A
  mod_a = Kip.load_module(realpath(joinpath(proj_a, "entry.jl")))
  result_a = Base.invokelatest(mod_a.from_a)
  println("A:\$result_a")

  # Modify shared deps (new content → new hash)
  write(joinpath(shared, "leaf.jl"), "greet() = \\"hi\\"\\n")
  write(joinpath(shared, "middle.jl"), "@use \\"./leaf.jl\\" greet\\nelaborate() = greet() * \\" earth\\"\\n")

  # Clear module identity cache
  leaf_rp = realpath(joinpath(shared, "leaf.jl"))
  middle_rp = realpath(joinpath(shared, "middle.jl"))
  println("MODULES BEFORE DELETE: ", join(keys(Kip.modules), " | "))
  println("LEAF_RP: ", leaf_rp)
  println("MIDDLE_RP: ", middle_rp)
  delete!(Kip.modules, leaf_rp)
  delete!(Kip.modules, middle_rp)
  println("MODULES AFTER DELETE: ", join(keys(Kip.modules), " | "))

  # Load project B with modified deps
  mod_b = Kip.load_module(realpath(joinpath(proj_b, "entry.jl")))
  result_b = Base.invokelatest(mod_b.from_b)
  println("B:\$result_b")

  # Check if shared deps loaded from cache
  for path in [realpath(joinpath(shared, "middle.jl")), realpath(joinpath(shared, "leaf.jl"))]
    (; pkg_id) = Kip.cache_identity(path)
    cached = haskey(Base.loaded_modules, pkg_id)
    println("CACHED \$(Kip.pkgname(path)):\$cached")
  end
  """

  errfile = tempname()
  out = read(pipeline(Cmd(`$julia --startup-file=no --project=$kip_root -e $script`), stderr=errfile), String)
  err = isfile(errfile) ? read(errfile, String) : ""
  rm(errfile, force=true)
  # Print stderr for debugging
  !isempty(err) && println("SUBPROCESS STDERR:\n", err)
  @test occursin("A:hello world from A", out)
  @test occursin("B:hi earth from B", out)
  @test occursin("CACHED middle:true", out)
  @test occursin("CACHED leaf:true", out)
end

@testset "toplevel_foreign_mutation detection" begin
  detect(src) = begin
    p = tempname() * ".jl"
    write(p, src)
    r = Kip.toplevel_foreign_mutation(p)
    rm(p, force=true)
    r
  end
  # the seam-fill forms a cache load would silently discard
  @test detect("@use \"./c\" SEAM\nSEAM[] = f") !== nothing
  @test detect("@use \"./c\" HANDLERS\nHANDLERS[\"x\"] = f") !== nothing
  @test detect("@use \"./c\" LIST\npush!(LIST, 1)") !== nothing
  @test detect("@use \"./c\" => C\nC.SEAM[] = f") !== nothing
  @test detect("@use \"./c\" S\nif ok\n  S[] = f\nend") !== nothing
  @test detect("@use \"./c\" CONF\nmerge!(CONF, other)") !== nothing
  # safe: the module's OWN state persists in its cache
  @test detect("const SEAM = Ref{Function}()\nSEAM[] = () -> 1") === nothing
  # safe: mutation inside a function runs at call time, not load time
  @test detect("@use \"./c\" S\nsetup() = (S[] = f)") === nothing
  # safe: no imports at all
  @test detect("const X = Dict()\nX[\"a\"] = 1") === nothing
end

@testset "cross-module seam fills survive cache round-trips" begin
  # seam_filler.jl fills a Ref owned by seam_lib.jl at top level. If it (or an
  # importer) ever loads from a .ji, the fill is discarded and the seam is
  # silently unset — so Kip must route the whole chain through include, in
  # every process, warm cache or cold.
  kip_root = dirname(@__DIR__)
  julia = joinpath(Sys.BINDIR, Base.julia_exename())
  script = """
  pushfirst!(LOAD_PATH, $(repr(kip_root)))
  using Kip
  mod = Kip.load_module(realpath(joinpath($(repr(fixtures)), "seam_user.jl")))
  println("SEAM: ", Base.invokelatest(mod.seam_value))
  """
  for run in 1:2   # run 2 exercises whatever caches run 1 left behind
    out = read(Cmd(`$julia --startup-file=no --project=$kip_root -e $script`), String)
    @test occursin("SEAM: 42", out)
  end
  # and neither the filler nor its importer ever got a .ji
  for f in ("seam_filler.jl", "seam_user.jl")
    p = realpath(joinpath(fixtures, f))
    (; pkg_id) = Kip.cache_identity(p)
    cdir = Base.compilecache_dir(pkg_id)
    @test !isdir(cdir) || !any(endswith(".ji"), readdir(cdir))
  end
end

@testset "a module's cache made against another build of its dep is skipped" begin
  # The compiled-files folder holds a build of a module for each Julia setup
  # that compiled it (a project, flags or CPU target of its own), and each
  # build names the builds of the modules it was compiled against. Here `top`
  # has one build made against each of two builds of `leaf`. The program has
  # the second `leaf` loaded already, so Kip must load the `top` made against
  # it. The other `top` would load a second copy of `leaf`, and `top`'s
  # `Thing` would be a different type from the program's.
  kip_root = dirname(@__DIR__)
  julia = joinpath(Sys.BINDIR, Base.julia_exename())
  tmp = mktempdir()
  src = joinpath(tmp, "src"); mkpath(src)
  write(joinpath(src, "leaf.jl"), "struct Thing end  # $(rand(UInt64))\n")
  write(joinpath(src, "top.jl"), "@use \"./leaf.jl\" Thing\nmake() = Thing()\n")
  sep = Sys.iswindows() ? ";" : ":"
  env = ["KIP_DIR" => joinpath(tmp, "kip"),
         "JULIA_DEPOT_PATH" => join([joinpath(tmp, "depot"); DEPOT_PATH], sep)]
  script = joinpath(tmp, "run.jl")
  write(script, raw"""
  pushfirst!(LOAD_PATH, ARGS[2])
  using Kip
  top = joinpath(ARGS[3], "top.jl")
  if ARGS[1] == "build"
    Kip.load_module(top)
  else
    leaf = joinpath(ARGS[3], "leaf.jl")
    (; hash, cache_name, pkg_id) = Kip.cache_identity(leaf)
    ji = joinpath(Base.compilecache_dir(pkg_id), ARGS[4])
    oc = Base.ocachefile_from_cachefile(ji)
    leafmod = Base._require_from_serialized(pkg_id, ji, isfile(oc) ? oc : nothing,
                                            joinpath(Kip.cache, hash, "src", cache_name * ".jl"))
    topmod = Kip.load_module(top)
    println("SAME: ", Base.invokelatest(topmod.make) isa leafmod.Thing)
  end
  """)
  run_phase(args...) = withenv(env...) do
    errfile = tempname()
    proc = pipeline(ignorestatus(`$julia --startup-file=no --project=$kip_root $script $args`), stderr=errfile)
    out = read(proc, String)
    err = read(errfile, String); rm(errfile)
    occursin("ERROR", err) && println("SUBPROCESS STDERR ($(args[1])):\n", err)
    out, err
  end
  # The subprocesses compile into the temporary depot, the first in their DEPOT_PATH.
  function cache_dir(file)
    p = joinpath(src, file)
    (; pkg_id) = Kip.cache_identity(p)
    joinpath(tmp, "depot", first(Base.cache_file_entry(pkg_id)))
  end
  dirs = [cache_dir("leaf.jl"), cache_dir("top.jl")]
  aside = joinpath(tmp, "aside")

  run_phase("build", kip_root, src)                       # leaf build 1, and top made against it
  for d in dirs, f in readdir(d)
    mkpath(joinpath(aside, basename(d))); mv(joinpath(d, f), joinpath(aside, basename(d), f))
  end
  run_phase("build", kip_root, src)                       # leaf build 2, and top made against it
  second = ""
  for d in dirs
    for f in readdir(d)
      endswith(f, ".dSYM") && (rm(joinpath(d, f), recursive=true); continue)
      stem, ext = split(f, "."; limit=2)
      renamed = first(stem, length(stem) - 5) * "zzzzz." * ext   # sorts after build 1
      mv(joinpath(d, f), joinpath(d, renamed))
      endswith(renamed, ".ji") && d == dirs[1] && (second = renamed)
    end
    for f in readdir(joinpath(aside, basename(d)))
      mv(joinpath(aside, basename(d), f), joinpath(d, f))
    end
  end
  @test count(endswith(".ji"), readdir(dirs[2])) == 2

  out, err = run_phase("check", kip_root, src, second)
  isempty(err) || println("SUBPROCESS STDERR:\n", err)
  @test occursin("SAME: true", out)
  @test !occursin("Replacing module", err)
end

@testset "concurrent compilation and multi-worktree cache isolation" begin
  kip_root = dirname(@__DIR__)
  julia = joinpath(Sys.BINDIR, Base.julia_exename())
  tmp = mktempdir()
  kip_dir = joinpath(tmp, "kip"); mkpath(kip_dir)
  depot = joinpath(tmp, "depot"); mkpath(depot)
  sep = Sys.iswindows() ? ";" : ":"
  env = ["KIP_DIR" => kip_dir,
         "JULIA_DEPOT_PATH" => join([depot; DEPOT_PATH], sep)]

  for wt in ("wt1", "wt2")
    d = joinpath(tmp, wt); mkpath(d)
    write(joinpath(d, "leaf.jl"), "struct Box; x::Int; end\nmake(x) = Box(x)\n")
    write(joinpath(d, "mid.jl"), "@use \"./leaf.jl\" Box make\nunbox(b::Box) = b.x + 1\nroundtrip(x) = unbox(make(x))\n")
    write(joinpath(d, "top.jl"), "@use \"./mid.jl\" roundtrip unbox\n@use \"./leaf.jl\" make\ncheck() = (roundtrip(41), unbox(make(41)))\n")
  end

  worker = joinpath(tmp, "worker.jl")
  write(worker, raw"""
  pushfirst!(LOAD_PATH, ARGS[1])
  using Kip
  m = Kip.load_module(realpath(ARGS[2]))
  println("RESULT:", Base.invokelatest(m.check))
  """)

  function run_concurrent(targets)
    logs = [tempname() for _ in targets]
    procs = withenv(env...) do
      map(eachindex(targets)) do i
        cmd = `$julia --startup-file=no --project=$kip_root $worker $kip_root $(targets[i])`
        run(pipeline(ignorestatus(cmd), stdout=logs[i], stderr=logs[i]); wait=false)
      end
    end
    for p in procs; wait(p); end
    outs = [read(l, String) for l in logs]
    foreach(l -> rm(l, force=true), logs)
    [(procs[i].exitcode, outs[i]) for i in eachindex(procs)]
  end

  try
    @testset "3 concurrent cold compiles of the same tree succeed without cache errors" begin
      results = run_concurrent([joinpath(tmp, "wt1", "top.jl") for _ in 1:3])
      for (rc, out) in results
        @test rc == 0
        @test occursin("RESULT:(42, 42)", out)
        @test !occursin("Invalid checksum", out)
        @test !occursin("Cache compilation failed", out)
        @test !occursin("Replacing module", out)
        @test !occursin("missing from the cache", out)
      end
    end

    @testset "two worktrees with identical files get distinct cache wrappers and never overwrite each other" begin
      wt1_leaf = realpath(joinpath(tmp, "wt1", "leaf.jl"))
      wt2_leaf = realpath(joinpath(tmp, "wt2", "leaf.jl"))
      k1 = Kip.cache_key(wt1_leaf)
      k2 = Kip.cache_key(wt2_leaf)
      @test k1 != k2

      results = run_concurrent([joinpath(tmp, "wt1", "top.jl"), joinpath(tmp, "wt2", "top.jl")])
      for (rc, out) in results
        @test rc == 0
        @test occursin("RESULT:(42, 42)", out)
        @test !occursin("Invalid checksum", out)
        @test !occursin("Cache compilation failed", out)
        @test !occursin("Replacing module", out)
      end

      w1 = read(joinpath(kip_dir, "cache", k1, "src", Kip.cache_identity(wt1_leaf).cache_name * ".jl"), String)
      w2 = read(joinpath(kip_dir, "cache", k2, "src", Kip.cache_identity(wt2_leaf).cache_name * ".jl"), String)
      @test occursin(wt1_leaf, w1) && !occursin(wt2_leaf, w1)
      @test occursin(wt2_leaf, w2) && !occursin(wt1_leaf, w2)
    end
  finally
    rm(tmp, recursive=true, force=true)
  end
end
