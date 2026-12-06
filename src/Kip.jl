__precompile__(true)

module Kip # start of module
using ProgressMeter
using MacroTools
import LibGit2
import TOML
import SHA

# Pkg and Git only load when Kip has to fetch or install something
const pkg_id = Base.PkgId(Base.UUID("44cfe95a-1eb2-52ea-b672-e2afdf69b78f"), "Pkg")
const git_id = Base.PkgId(Base.UUID("d7ba0133-e1db-5d97-8f8c-041e4b3a1eb2"), "Git")
load_pkg() = Base.require(pkg_id)
git(args...) = Base.invokelatest(Base.require(git_id).git, args...)
const PKG_LOCK = ReentrantLock()
function ensure_load_path!(dir::AbstractString)
  isempty(dir) && return nothing
  lock(PKG_LOCK) do
    dir in LOAD_PATH || pushfirst!(LOAD_PATH, String(dir))
  end
  nothing
end
"Run `f` with `base` as the active project"
with_project(f, base) = begin
  old = Base.ACTIVE_PROJECT[]
  try
    Base.ACTIVE_PROJECT[] = base
    f()
  finally
    Base.ACTIVE_PROJECT[] = old
  end
end

include("./deps.jl")

# `__init__` gives these their values. They have types so that Julia knows what
# the code that reads them does. Without the types, that code is compiled again
# each time a package adds a method to a function like `joinpath` or `in`.
global initial_pwd::String
global home::String
global repos::String
global fallback_repos::Vector{String}
global refs::String
global cache::String
global stdlib::Set{String}
global stdlib_uuids::Dict{String,String}

"""
Call `f` so that Julia doesn't tie the caller's compiled code to `f`'s. Kip
uses it for the work that's rare or slow: a clone, a checkout, an install, a
compile. Those go deep into LibGit2, Pkg and Julia's own loader, and a package
that adds a method often makes Julia throw their compiled code away. If
`require` called them directly, its compiled code would go too, and each
program would spend seconds compiling `require` again.
"""
apart(f, args...; kw...) = Base.invokelatest(f, args...; kw...)

"""
The settings that Kip compiles each file with. A program can run with `-O0` or
`-O1`, as a test does to start sooner. Julia would then compile the files that
it loads with that level too, and a program that runs at full speed could get
those slow files later. So Kip compiles with at least the usual level, `-O2`,
and one set of compiled files serves both kinds of program.
"""
cache_flags() = (f = Base.CacheFlags(); Base.CacheFlags(f; opt_level=max(f.opt_level, 2)))

__init__() = begin
  global initial_pwd = pwd()
  global home = get(ENV, "KIP_DIR", joinpath(homedir(), ".kip"))
  global repos = joinpath(home, "repos")
  global fallback_repos = String[]
  global refs = joinpath(home, "refs")
  global cache = joinpath(home, "cache")
  global stdlib = isdir(Sys.STDLIB) ? Set(readdir(Sys.STDLIB)) : Set{String}()
  global stdlib_uuids = Dict{String,String}()
  # A program that was built ahead of time starts with the folders its packages had during the build
  empty!(checkouts)
  @lock _cache_locks_guard begin
    empty!(_cache_locks)
    empty!(_held_pidfiles)
  end
  if isdir(Sys.STDLIB)
    for d in readdir(Sys.STDLIB)
      proj = joinpath(Sys.STDLIB, d, "Project.toml")
      if isfile(proj)
        p = TOML.parsefile(proj)
        haskey(p, "name") && haskey(p, "uuid") && (stdlib_uuids[p["name"]] = p["uuid"])
      end
    end
  end
end

const absolute_path = r"^/"
const relative_path = r"^\.{1,2}"
const gh_shorthand = r"
  ^github.com/  # all github paths start the same way
  ([\w\-.]+)    # username
  /
  ([\w\-.]+)    # repo
  (?:@([^/]+))? # commit, tag, branch, or semver query (defaults to latest commit)
  (?:/(.+))?    # path to the module inside the repo (optional)
  $
"x

"""
Update all 3rd party repositories
"""
update() =
  @showprogress "Updating packages..." for repopath in gitrepos(repos)
    try
      cd(repopath) do
        branch = read(git(["symbolic-ref", "--short", "HEAD"], String))|>rstrip
        run(git(["pull", "--ff-only", "origin", branch]))
      end
    catch
      @warn "unable to update $repopath"
    end
  end

isrepo(dir) = isdir(joinpath(dir, ".git"))

gitrepos(dir) = begin
  isrepo(dir) && return [dir]
  # A link is a package that you're writing, from `link()`. Its own folder has your changes, so `update` leaves it alone
  children = filter(p -> isdir(p) && !islink(p), map(n->joinpath(dir,n), readdir(dir)))
  reduce(append!, map(gitrepos, children), init=[])
end

"""
symlink a package which you are developing locally so that it can be
`@use`d as if it was remote. This just save you running `Kip.update()`
all the time
"""
link(pkg=pwd()) = begin
  pkg = realpath(pkg)
  from = target_path(pkg)
  from|>dirname|>mkpath
  isdir(from) && rm(from, recursive=true)
  islink(from) && rm(from)
  symlink(pkg, from)
end

"""
Remove a symlink created by `link()`
"""
unlink(pkg=pwd()) = begin
  from = target_path(pkg)
  islink(from) && rm(from)
end

target_path(pkg) = begin
  repo = LibGit2.GitRepo(pkg)
  remote = LibGit2.remotes(repo)[1]
  url = LibGit2.get(LibGit2.GitRemote, repo, remote)|>LibGit2.url
  name = match(r"github.com/([\w\-.]+/[\w\-.]+)\.git", url)[1]
  joinpath(repos, name)
end

"""
Convert a `spec`, as in `@use [spec]`, to its local storage location
"""
dir(spec::String) = begin
  user,reponame = match(gh_shorthand, spec).captures
  something(findrepo(user, reponame), joinpath(repos, user, reponame))|>realpath
end

"Run Julia's conventional install hook"
function build(pkg::AbstractString)
  deps = joinpath(pkg, "deps")
  isdir(deps) && isfile(joinpath(deps, "build.jl")) && cd(build, deps)
end
build() = run(`julia --startup-file=no build.jl`)

"Determine a sensible name for a Package defined in `path`"
pkgname(path::AbstractString) = begin
  name = if basename(path) == "main.jl"
    dir = basename(dirname(path))
    if dir == "src"
      basename(dirname(dirname(path)))
    elseif occursin(r"^[0-9a-f]{40}$", dir)
      # Skip git commit hash directories (e.g. ~/.kip/refs/user/Repo.jl/HASH/main.jl)
      basename(dirname(dirname(path)))
    else
      dir
    end
  elseif isdirpath(path)
    dir = basename(dirname(path))
    if occursin(r"^[0-9a-f]{40}$", dir)
      # Skip git commit hash directories (e.g. ~/.kip/refs/user/Repo.jl/HASH/)
      basename(dirname(dirname(path)))
    else
      dir
    end
  else
    basename(path)
  end
  first(splitext(name))
end

"Try some sensible defaults if `path` doesn't already refer to a file"
function complete(path::AbstractString, pkgname::AbstractString=pkgname(path))
  for p in (path,
            path * ".jl",
            joinpath(path, "main.jl"),
            joinpath(path, "src", pkgname * ".jl"))
    isfile(p) && return (realpath(p), pkgname)
  end

  error("$path can not be completed to a file")
end

struct FrozenRepo
  path::String
end
LibGit2.path(r::FrozenRepo) = r.path

function head_name(repo::LibGit2.GitRepo)
  cd(LibGit2.path(repo)) do
    rstrip(read(git(["rev-parse", "--short", "HEAD"])::Cmd, String))
  end
end

function checkout_repo(repo::FrozenRepo, username, reponame, tag)
  # Find the most recent snapshot — all versions are already cached.
  # readdir order is alphabetical (commit hashes, i.e. arbitrary), so pick
  # by mtime or a stale snapshot can shadow the latest one.
  snap_dir = joinpath(refs, username, reponame)
  if isdir(snap_dir)
    entries = filter(isdir, readdir(snap_dir, join=true))
    isempty(entries) || return argmax(mtime, entries)
  end
  repo.path
end

function checkout_repo(repo::LibGit2.GitRepo, username, reponame, tag)
  # A new repository has no commit yet, so there's nothing to snapshot, and
  # `isdirty` would fail to find HEAD
  LibGit2.isorphan(repo) && return LibGit2.path(repo)
  # Can't do anything with a dirty repo so we have to use it as is
  LibGit2.isdirty(repo) && return LibGit2.path(repo)
  # Hot reload sets KIP_WORKTREE: it watches the files a program loaded, and a
  # save in a snapshot's copy of a repository would never reach the program
  haskey(ENV, "KIP_WORKTREE") && (isnothing(tag) || head_name(repo) == tag) && return LibGit2.path(repo)
  # checkout the specified tag/branch/commit
  if isnothing(tag) || head_name(repo) == tag
    nothing # already in the right place
  elseif occursin(semver_regex, tag)
    tags = LibGit2.tag_list(repo)
    v,idx = findmax(semver_query(tag), VersionNumber(t) for t in tags)
    @assert idx > 0 "$username/$reponame has no tag matching $tag. Try again after running Kip.update()"
    LibGit2.checkout!(repo, LibGit2.revparseid(repo, tags[idx]) |> string)
  else
    branch = LibGit2.lookup_branch(repo, tag)
    @assert !isnothing(branch) "$repo has no branch $tag"
    LibGit2.branch!(repo, tag)
  end

  # make a copy of the repository in its current state
  dest = joinpath(refs, username, reponame, string(LibGit2.head_oid(repo)))
  isdir(dest) || snapshot(repo, dest)
  dest
end

# The folder that each package was loaded from. A repository can change while a
# program runs: a commit gives it a new snapshot, and an edit makes it dirty,
# so `checkout_repo` would give its working tree and not its snapshot. A
# program that loaded more of the package after that would get a second copy
# of it, with types that don't match the first copy's. So a package keeps the
# folder it was first loaded from until the program ends.
#
# Each key has the place of the package's repository under `repos`, and the
# tag. A program that's built ahead of time, like an app, has the folders that
# were found while it was built. It can run on another machine, or give `repos`
# a new value, and then those folders aren't the ones to use. With the place in
# the key, a package under a new `repos` is looked for again. `__init__` also
# forgets every folder when a program starts.
const checkouts = Dict{Tuple{String,String,Union{Nothing,String}},String}()

"The folder to load `username/reponame` at `tag` from. `checkout_repo` picks it the first time, and it stays the same after that."
checkout(repo, username, reponame, tag) =
  get!(() -> apart(checkout_repo, repo, username, reponame, tag)::String, checkouts,
       (joinpath(repos, username, reponame), LibGit2.path(repo), isnothing(tag) ? nothing : String(tag)))

function snapshot(repo, dest)
  isdir(dest) && return dest
  parent = dirname(dest)
  mkpath(parent)
  tmp = joinpath(parent, ".tmp.$(basename(dest)).$(getpid()).$(rand(UInt32))")
  try
    mkpath(tmp)
    src = LibGit2.path(repo)
    for name in readdir(src)
      name != ".git" && cp(joinpath(src, name), joinpath(tmp, name))
    end
    build(tmp)
    try
      mv(tmp, dest)
    catch
      # Another process finished the same commit snapshot concurrently; keep theirs
      isdir(dest) || rethrow()
    end
  finally
    ispath(tmp) && rm(tmp, recursive=true, force=true)
  end
  dest
end

"""
Get the directory the current file is stored in. If your in the REPL
it will just return `pwd()`
"""
macro dirname() source_dir() end

function source_dir()
  Base.source_path() ∈ ["" nothing] ? entry_path() : dirname(realpath(Base.source_path()))
end

function entry_path()
  isempty(ARGS) ? pwd() : dirname(joinpath(pwd(), ARGS[end]))
end

"""
The name of the package `path` belongs to. Used to namespace a module so two
files that share a basename across *different* packages don't collide as root
modules — e.g. jkroso/LLM.jl's `providers/xai.jl` and a local
`scan/parsers/xai.jl` would both otherwise be `⭒xai`.

A cached GitHub dependency lives at
`~/.kip/refs/<user>/<Repo>.jl/<40-hex-commit>/<subpath>`, so its package is the
directory just above the commit-hash dir (with the `.jl` extension dropped). A
local file has no such marker, so fall back to `local_owner`, by default the
entry-point directory's name.
"""
function owner_name(path::AbstractString, local_owner::AbstractString=basename(entry_path()))
  parts = splitpath(path)
  i = findfirst(p -> occursin(r"^[0-9a-f]{40}$", p), parts)
  i !== nothing && i > 1 && return first(splitext(parts[i - 1]))
  local_owner
end

"""
The name of the wrapper module for the file at `path`. It can't clash with a
binding inside the module (a ⭒ prefix or a / separator — neither is a legal
identifier char), and two same-basename files from different packages get
distinct names: `main.jl` keeps the bare `⭒<pkg>` form, everything else is
`<owner-initial>/<base>`.
"""
function module_name(path::AbstractString, name::AbstractString=pkgname(path); owner::AbstractString=owner_name(path))
  basename(path) == "main.jl" && return Symbol(:⭒, name)
  Symbol(isempty(owner) ? '⭒' : first(owner), '/', first(splitext(basename(path))))
end

"Require `path` relative to the current module"
function require(path::AbstractString)
  require(path, source_dir())
end

const modules = Dict{String,Module}()

# Paths whose module was produced via include-fallback (not precompiled).
# Tracked so siblings that @use any of these paths can see the mismatch
# and fall back too, keeping module identity consistent across the graph.
const fallback_paths = Set{String}()

"Require `path` relative to `base`"
function require(path::AbstractString, base::AbstractString)
  startswith(path, "~/") && (path = homedir() * path[2:end])
  if occursin(absolute_path, path)
    load_module(first(complete(path)))
  elseif occursin(relative_path, path)
    load_module(first(complete(normpath(base, path))))
  else
    m = match(gh_shorthand, path)
    @assert m != nothing  "unable to resolve '$path'"
    username,reponame,tag,subpath = m.captures
    pkgname = splitext(reponame)[1]
    repo = getrepo(username, reponame)
    if is_pkg3_pkg(LibGit2.path(repo))
      get!(() -> apart(require_package, repo, String(base), String(pkgname), tag)::Module, modules, path)
    else
      package = checkout(repo, username, reponame, tag)
      file, pkgname = if isnothing(subpath)
        complete(package, pkgname)
      else
        complete(joinpath(package, subpath))
      end
      load_module(file)
    end
  end
end

"Load the Julia package in `repo`. Installs or updates it in `initial_pwd` (falling back to `base`) first."
function require_package(repo, base::String, pkgname::String, tag)
  if repo isa FrozenRepo || Base.generating_output()
    pkg_id, env_dir = if (uuid = installed_uuid(base, pkgname)) !== nothing
      (Base.PkgId(Base.UUID(uuid), pkgname), base)
    elseif !isempty(initial_pwd) && (uuid = installed_uuid(initial_pwd, pkgname)) !== nothing
      (Base.PkgId(Base.UUID(uuid), pkgname), initial_pwd)
    else
      (Base.identify_package(pkgname), nothing)
    end
    pkg_id === nothing && error("$pkgname not installed; can't install in frozen/compilation mode")
    if env_dir !== nothing && isnothing(Base.locate_package(pkg_id))
      ensure_load_path!(env_dir)
    end
    return Base.require(pkg_id)
  end
  target = isempty(initial_pwd) ? base : initial_pwd
  # Load Pkg and (when available) Git before acquiring PKG_LOCK to avoid AB-BA deadlock with Base.require_lock
  P = load_pkg()
  G = Base.locate_package(git_id) !== nothing ? Base.require(git_id) : nothing
  pkg_id = lock(PKG_LOCK) do
    with_project(target) do
      if is_installed(target, pkgname)
        update_pkg(repo, tag, G)
      else
        add_pkg(repo, tag, P)
      end
      uuid = installed_uuid(target, pkgname)
      uuid === nothing && error("$pkgname was not found in $(project_file(target)) after installation")
      ensure_load_path!(target)
      Base.PkgId(Base.UUID(uuid), pkgname)
    end
  end
  Base.require(pkg_id)
end

function project_file(dir::AbstractString)
  isempty(dir) && return nothing
  for file in ("JuliaProject.toml", "Project.toml")
    p = joinpath(dir, file)
    isfile(p) && return p
  end
  nothing
end

function installed_uuid(dir::AbstractString, pkgname::AbstractString)
  file = project_file(dir)
  isnothing(file) && return nothing
  get(get(TOML.parsefile(file), "deps", empty_deps), pkgname, nothing)
end

is_installed(base, pkgname) = installed_uuid(base, pkgname) !== nothing

function default_branch(repo)
  repo isa LibGit2.GitRepo || return nothing
  try
    LibGit2.isattached(repo) || return nothing
    head = LibGit2.head(repo)
    try
      LibGit2.shortname(head)
    finally
      close(head)
    end
  catch e
    e isa LibGit2.GitError && return nothing
    rethrow()
  end
end

function add_pkg(repo, tag, P=load_pkg())
  remotes = LibGit2.remotes(repo)
  url = if isempty(remotes)
    LibGit2.path(repo)
  else
    remote_name = "origin" in remotes ? "origin" : remotes[1]
    remote = LibGit2.get(LibGit2.GitRemote, repo, remote_name)
    try
      LibGit2.url(remote)
    finally
      close(remote)
    end
  end
  rev = isnothing(tag) ? default_branch(repo) : tag
  spec = rev === nothing ?
    Base.invokelatest(P.PackageSpec; url=url) :
    Base.invokelatest(P.PackageSpec; url=url, rev=rev)
  buf = IOBuffer()
  try
    Base.invokelatest(P.add, spec; io=buf)
  catch err
    detail = strip(String(take!(buf)))
    isempty(detail) && rethrow()
    error(sprint(showerror, err), "\n", last(split(detail, '\n')))
  end
end

function update_pkg(repo, tag, G=nothing)
  G === nothing && return
  LibGit2.isorphan(repo) && return
  LibGit2.isdirty(repo) && return
  isempty(LibGit2.remotes(repo)) && return
  tag_str = isnothing(tag) ? default_branch(repo) : tag
  isnothing(tag_str) && return
  LibGit2.fetch(repo)
  repopath = LibGit2.path(repo)
  changes = parse(Int, read(Base.invokelatest(G.git, ["-C", repopath, "rev-list", "HEAD...$tag_str", "--count"]), String))
  changes > 0 && run(Base.invokelatest(G.git, ["-C", repopath, "checkout", tag_str]))
end

function install_pkg!(pkg::AbstractString)
  ensure_load_path!(initial_pwd)
  isnothing(Base.identify_package(String(pkg))) || return nothing
  # Load Pkg before acquiring PKG_LOCK to avoid AB-BA deadlock with Base.require_lock
  P = load_pkg()
  lock(PKG_LOCK) do
    isnothing(Base.identify_package(String(pkg))) || return nothing
    buf = IOBuffer()
    with_project(initial_pwd) do
      try
        Base.invokelatest(P.add, String(pkg); io=buf)
      catch err
        detail = strip(String(take!(buf)))
        isempty(detail) && rethrow()
        error(sprint(showerror, err), "\n", last(split(detail, '\n')))
      end
    end
  end
  nothing
end

"Where `user/repo` lives on this Mac: in `repos` first, then in `fallback_repos`, or `nothing` if absent."
function findrepo(user, repo)
  p = joinpath(repos, user, repo)
  isdir(p) && return p
  for dir in fallback_repos
    p = joinpath(dir, user, repo)
    isdir(p) && return p
  end
  nothing
end

"True when `user/repo` is already present in `repos` or `fallback_repos`."
hasrepo(user, repo) = findrepo(user, repo) !== nothing

function getrepo(user, repo)
  localpath = findrepo(user, repo)
  if localpath !== nothing
    try
      LibGit2.GitRepo(localpath)
    catch
      FrozenRepo(localpath)
    end
  else
    apart(LibGit2.clone, "https://github.com/$user/$repo.git", joinpath(repos, user, repo))::LibGit2.GitRepo
  end
end

function is_pkg3_pkg(dir::String)
  isfile(joinpath(dir, "REQUIRE")) && return true
  for file in ("JuliaProject.toml", "Project.toml")
    path = joinpath(dir, file)
    isfile(path) || continue
    parsed = try
      TOML.parsefile(path)
    catch e
      e isa TOML.ParserError && return true
      rethrow()
    end
    name = parsed isa AbstractDict ? get(parsed, "name", nothing) : nothing
    (name isa AbstractString && !isempty(name)) || return false
    endswith(basename(rstrip(dir, ('/', '\\'))), ".lad") && isfile(joinpath(dir, "main.jl")) && return false
    return true
  end
  false
end

"Eval a module and return the value of it's last expression"
eval_module(path) = Base.include(get_module(path), path)

function get_module(path, name=pkgname(path); interactive=false)
  get!(modules, path) do
    mod = Module(free_name(module_name(path, name), path))
    Core.eval(mod, Expr(:toplevel,
                        :(using Kip),
                        interactive ? :(using InteractiveUtils) : nothing,
                        :(eval(x) = Core.eval($mod, x)),
                        :(eval(m, x) = Core.eval(m, x)),
                        :(include(path) = Base.include($mod, path))))
    mod
  end
end

"""
`name`, or a longer form of it when another module that's loaded has that name
already: two files of one package with the same name, like `sketch.jl` and
`cad/sketch.jl`, would both be `L/sketch`. The longer form has the file's
folders, as many as it takes: `L/cad/sketch`.

Julia finds a module that a compiled cache needs by its name. With two
modules of one name it finds one of them, and refuses each cache that needs
the other.
"""
function free_name(name::Symbol, path::AbstractString)
  # A module is in Julia's table once its file has loaded, and in Kip's own from the start
  taken(n) = haskey(Base.loaded_modules, Base.PkgId(nothing, String(n))) || any(m -> nameof(m) === n, values(modules))
  taken(name) || return name
  text = String(name)
  i = findlast('/', text)
  head = i === nothing ? text * "/" : text[1:i]
  parts = splitpath(first(splitext(path)))
  for n in 2:length(parts)
    longer = Symbol(head, join(parts[end-n+1:end], '/'))
    taken(longer) || return longer
  end
  Symbol(head, first(splitext(path)))
end

"""
Make `mod`, a module that a file was included into, a root module as Julia
means it: a module that is its own parent, in the table that Julia finds a
cache's needed modules in. `Module(name)` gives it Main for a parent.

It matters in a program whose image holds such modules, like an app that
was built with KIP_FROZEN. When that program compiles a cache of a package,
the cache lists every root module of the program by name, and the program
loads the cache only if it finds each of them by that name.
"""
function make_root!(mod::Module)
  parentmodule(mod) === mod || ccall(:jl_set_module_parent, Cvoid, (Any, Any), mod, mod)
  Base.register_root_module(mod)
  isdefined(Base, :loaded_precompiles) && @lock Base.require_lock begin
    mods = get!(Vector{Module}, Base.loaded_precompiles, Base.PkgId(mod))
    mod in mods || push!(mods, mod)
  end
  mod
end

"Generate a deterministic UUID from a content hash string"
function deterministic_uuid(hash::String)
  h = hash[1:min(32, length(hash))]
  h = rpad(h, 32, '0')
  Base.UUID(parse(UInt128, h, base=16))
end

"Get the content hash of a file or source string"
content_hash(path::String) = source_hash(read(path))
source_hash(source) = bytes2hex(SHA.sha256(source))

"""
Cache key for the file at `path`: SHA-256 of its normalized path, its own
source bytes, and the cache keys of its direct `@use` file dependencies.

Two worktrees with identical unchanged files get distinct keys (so they never
overwrite each other's wrappers or thrash each other's `.ji` files), while
shared GitHub snapshots under `~/.kip/refs/...` share the same `realpath` and
keep a single compiled cache across projects.
"""
function cache_key(path::String, source::Union{String,Nothing}=nothing;
                   visited::Set{String}=Set{String}(),
                   memo::Dict{String,String}=Dict{String,String}())
  rpath = ispath(path) ? realpath(path) : path
  if source === nothing && haskey(memo, rpath)
    return memo[rpath]
  end
  src = source === nothing ? read(rpath, String) : source
  ctx = SHA.SHA256_CTX()
  SHA.update!(ctx, codeunits(rpath)); SHA.update!(ctx, UInt8[0])
  SHA.update!(ctx, codeunits(src)); SHA.update!(ctx, UInt8[0])
  if !(rpath in visited)
    push!(visited, rpath)
    try
      for (dep_path, _) in find_use_deps(src, dirname(rpath))
        dep_key = cache_key(dep_path; visited, memo)
        SHA.update!(ctx, codeunits(dep_key)); SHA.update!(ctx, UInt8[0])
      end
    finally
      delete!(visited, rpath)
    end
  end
  key = bytes2hex(SHA.digest!(ctx))
  source === nothing && (memo[rpath] = key)
  key
end

"Compute the cache key, wrapper module name, and `PkgId` for `path`."
function cache_identity(path::String, name::String=pkgname(path);
                        source::Union{String,Nothing}=nothing,
                        memo::Dict{String,String}=Dict{String,String}())
  hash = cache_key(path, source; memo)
  cache_name = valid_identifier(replace(name, r"[^\w]" => "_") * "_" * hash[1:3])
  pkg_id = Base.PkgId(deterministic_uuid(hash), cache_name)
  (; hash, cache_name, pkg_id)
end

"""
Write `content` to `dest` atomically (temp file + `mv`), skipping the write
when `dest` already holds the exact same bytes. Avoids truncating wrapper files
while another process is reading them and avoids unnecessary mtime bumps.
"""
function atomic_write_if_changed(dest::String, content::String)
  if isfile(dest)
    try
      read(dest, String) == content && return
    catch
    end
  end
  dir = dirname(dest)
  mkpath(dir)
  tmp = joinpath(dir, ".tmp.$(basename(dest)).$(getpid()).$(rand(UInt32))")
  try
    write(tmp, content)
    mv(tmp, dest; force=true)
  catch
    rm(tmp, force=true)
    rethrow()
  end
end

const _cache_locks_guard = ReentrantLock()
const _cache_locks = Dict{String,ReentrantLock}()
const _held_pidfiles = Set{String}()

"""
Run `f()` while holding a cross-process pidfile lock (and an in-process
`ReentrantLock`) for `pkg_id`'s compile cache directory. Re-entrant within the
same task so nested calls never self-deadlock.
"""
function with_cache_lock(f, pkg_id::Base.PkgId)
  cache_dir = Base.compilecache_dir(pkg_id)
  mkpath(cache_dir)
  pidfile = joinpath(cache_dir, ".kip.pidfile")
  rl = @lock _cache_locks_guard get!(ReentrantLock, _cache_locks, pidfile)
  @lock rl begin
    if pidfile in _held_pidfiles || !isdefined(Base, :mkpidlock_hook)
      return f()
    end
    push!(_held_pidfiles, pidfile)
    try
      Base.invokelatest(Base.mkpidlock_hook, f, pidfile; stale_age=30)
    finally
      delete!(_held_pidfiles, pidfile)
    end
  end
end

"Ensure a string is a valid Julia identifier (starts with a letter)"
valid_identifier(s::String) = occursin(r"^[A-Za-z]", s) ? s : "M_" * s

const kip_uuid = "c32b5c58-9bcc-11e8-1f8b-492a5c8a885c"

"Scan source for package dependencies (@use PkgName, using, import)"
function find_use_packages(source::String)
  pkgs = String[]
  for line in split(source, "\n")
    line = strip(line)
    # Match @use PkgName, @use PkgName:..., @use PkgName.sub, @use PkgName name1 name2
    m = match(r"^@use\s+([A-Za-z]\w*)", line)
    !isnothing(m) && m[1] ∉ pkgs && push!(pkgs, m[1])
    # Also match @use (PkgName.sub)
    m2 = match(r"^@use\s+\(?([A-Za-z]\w*)[\.\)]", line)
    !isnothing(m2) && m2[1] ∉ pkgs && push!(pkgs, m2[1])
    # Match using/import PkgName
    m3 = match(r"^(?:using|import)\s+([A-Z]\w*)", line)
    !isnothing(m3) && m3[1] ∉ pkgs && push!(pkgs, m3[1])
  end
  pkgs
end

"Scan source for @use path patterns and return resolved (path, name) pairs"
function find_use_deps(source::String, base::String)
  deps = Tuple{String,String}[]
  use_prefix = nothing  # tracks prefix from @use "prefix" [ ... ] blocks
  for line in split(source, "\n")
    line = strip(line)
    # Track @use "prefix" [ bracket blocks that span multiple lines. The
    # `\s*$` anchor is load-bearing: without it a single-line form like
    # `@use "pkg" ["sub" X] Y` would falsely set use_prefix and skip the
    # line entirely, losing both the main dep and the bracketed subdep.
    bm = match(r"^@use\s+\"([^\"]+)\"\s*\[\s*$", line)
    if !isnothing(bm)
      use_prefix = bm[1]
      continue
    end
    if !isnothing(use_prefix) && startswith(line, "]")
      use_prefix = nothing
      continue
    end
    # Match sub-paths inside bracket block: "subpath" ...
    if !isnothing(use_prefix)
      sm = match(r"^\"([^\"]+)\"", line)
      if !isnothing(sm)
        p = normpath(use_prefix, sm[1])
        resolve_use_dep!(deps, p, base)
        continue
      end
    end
    m = match(r"^@use\s+\"([^\"]+)\"", line)
    isnothing(m) && continue
    resolve_use_dep!(deps, m[1], base)
    # Also extract inline bracket subpaths: ["subpath" ...] on the same line
    for bm in eachmatch(r"\[\"([^\"]+)\"", line)
      p = normpath(m[1], bm[1])
      resolve_use_dep!(deps, p, base)
    end
  end
  deps
end

function resolve_use_dep!(deps, p, base)
  startswith(p, "~/") && (p = homedir() * p[2:end])
  if occursin(absolute_path, p)
    path, name = complete(p)
    any(d -> d[1] == path, deps) || push!(deps, (path, name))
  elseif occursin(relative_path, p)
    path, name = complete(normpath(base, p))
    any(d -> d[1] == path, deps) || push!(deps, (path, name))
  else
    gm = match(gh_shorthand, p)
    if !isnothing(gm)
      username, reponame, tag, subpath = gm.captures
      pkgn = splitext(reponame)[1]
      try
        repo = getrepo(username, reponame)
        if !is_pkg3_pkg(LibGit2.path(repo))
          package = checkout(repo, username, reponame, tag)
          path, name = if isnothing(subpath)
            complete(package, pkgn)
          else
            complete(joinpath(package, subpath))
          end
          any(d -> d[1] == path, deps) || push!(deps, (path, name))
        end
      catch e
        @debug "Failed to resolve github dep $p" exception=e
      end
    end
  end
end

"""
Walk the full @use dependency tree from an entry file.
Returns (all_packages, file_deps, pkg3_repos) where:
- all_packages: Set{String} of all Julia package names across the tree
- file_deps: Vector{Tuple{String,String}} of (path, name) in post-order (deps before dependents)
- pkg3_repos: Vector{String} of local paths to Pkg3 github repos for the unified environment
"""
function collect_all_deps(entry_path::String)
  all_packages = Set{String}()
  file_deps = Tuple{String,String}[]
  pkg3_repos = String[]
  visited = Set{String}()

  function walk(path::String)
    path in visited && return
    push!(visited, path)
    source = read(path, String)
    base = dirname(path)

    # Collect Julia package names from this file
    for pkg in find_use_packages(source)
      push!(all_packages, pkg)
    end

    # Collect and recurse into file-based deps
    for (dep_path, dep_name) in find_use_deps(source, base)
      walk(dep_path)
    end

    # Collect Pkg3 github repos referenced in this file
    for line in split(source, "\n")
      line = strip(line)
      m = match(r"^@use\s+\"([^\"]+)\"", line)
      isnothing(m) && continue
      gm = match(gh_shorthand, m[1])
      isnothing(gm) && continue
      username, reponame, tag, subpath = gm.captures
      try
        repo = getrepo(username, reponame)
        if is_pkg3_pkg(LibGit2.path(repo))
          localpath = realpath(LibGit2.path(repo))
          localpath ∉ pkg3_repos && push!(pkg3_repos, localpath)
        end
      catch
      end
    end

    # Post-order: add this file after its deps
    name = pkgname(path)
    any(d -> d[1] == path, file_deps) || push!(file_deps, (path, name))
  end

  walk(entry_path)
  (all_packages, file_deps, pkg3_repos)
end

"""
    compile(path::String) -> String

Compile all transitive `@use` deps of a Kip entry file. The entry file acts
as a package context — its deps are compiled into a stable cache directory
derived from the initial PWD, but the entry file itself is not compiled.

Returns the resolved source path of the entry file.
"""
function compile(path::String)
  path, name = complete(path)
  path = realpath(path)

  # Derive output directory from initial PWD (stable across runs for the same project)
  pwd_hash = bytes2hex(SHA.sha256(Vector{UInt8}(initial_pwd)))[1:16]
  output_dir = joinpath(cache, pwd_hash)
  mkpath(output_dir)

  # Walk the full dependency tree
  all_packages, file_deps, pkg3_repos = collect_all_deps(path)

  # Compile all deps in post-order, skipping the main file itself
  memo = Dict{String,String}()
  for (dep_path, dep_name) in file_deps
    dep_path == path && continue
    compile_single(dep_path, dep_name; output_dir, memo)
  end
  path
end

"Compile a single file to a .ji cache. Returns .ji path on success, .jl path on failure."
function compile_single(path::String, name::String; output_dir::Union{String,Nothing}=nothing, memo::Dict{String,String}=Dict{String,String}())
  source = read(path, String)
  (; hash, cache_name, pkg_id) = cache_identity(path, name; source, memo)

  # Place the synthetic package in output_dir if provided, otherwise global cache
  file_dep_info = collect_file_dep_info(source, dirname(path); memo)
  pkg_dir, pkg_id = create_cache_package(path, hash, cache_name, source; file_deps=file_dep_info, output_dir, memo)

  if pkg_dir ∉ LOAD_PATH
    pushfirst!(LOAD_PATH, pkg_dir)
  end

  # Already compiled? Return existing compatible .ji
  existing = first_compatible_ji(pkg_id)
  existing !== nothing && return existing

  # Serialize compilation per pkg_id across processes
  with_cache_lock(pkg_id) do
    existing = first_compatible_ji(pkg_id)
    existing !== nothing && return existing

    src_path = joinpath(pkg_dir, "src", "$cache_name.jl")
    old_auto = get(ENV, "JULIA_PKG_PRECOMPILE_AUTO", nothing)
    old_git_prompt = get(ENV, "GIT_TERMINAL_PROMPT", nothing)
    ENV["JULIA_PKG_PRECOMPILE_AUTO"] = "0"
    ENV["GIT_TERMINAL_PROMPT"] = "0"
    stderr_buf = IOBuffer()
    try
      ji_path, _ = Base.compilecache(pkg_id, src_path, stderr_buf)
      stderr_output = String(take!(stderr_buf))
      isempty(stderr_output) || print(stderr, stderr_output)
      return ji_path
    catch e
      stderr_output = String(take!(stderr_buf))
      isempty(stderr_output) || print(stderr, stderr_output)
      @warn "Compilation failed for $path" exception=e
      return path
    finally
      if isnothing(old_auto)
        delete!(ENV, "JULIA_PKG_PRECOMPILE_AUTO")
      else
        ENV["JULIA_PKG_PRECOMPILE_AUTO"] = old_auto
      end
      if isnothing(old_git_prompt)
        delete!(ENV, "GIT_TERMINAL_PROMPT")
      else
        ENV["GIT_TERMINAL_PROMPT"] = old_git_prompt
      end
    end
  end
end



"Compute (dep_path, cache_name, dep_hash) tuples for all file-based @use deps of a source file"
function collect_file_dep_info(source::String, base::String; memo::Dict{String,String}=Dict{String,String}())
  file_dep_info = Tuple{String,String,String}[]
  for (fdp, _) in find_use_deps(source, base)
    (; hash, cache_name) = cache_identity(fdp, pkgname(fdp); memo)
    push!(file_dep_info, (fdp, cache_name, hash))
  end
  file_dep_info
end

const _pkg_deps_loaded = Set{String}()

"""
Ensure all Julia package deps in a file's transitive @use tree are loaded in
the current process. This puts them in Base.loaded_modules so compilecache
passes them as concrete_deps to subprocesses — no Manifest.toml needed.
"""
function ensure_pkg_deps_loaded!(path::String)
  path in _pkg_deps_loaded && return
  push!(_pkg_deps_loaded, path)
  source = read(path, String)
  base = dirname(path)
  # Recurse into file deps first
  for (dep_path, _) in find_use_deps(source, base)
    try ensure_pkg_deps_loaded!(dep_path) catch; end
  end
  pkgs = filter(find_use_packages(source)) do pkg
    pkg ∉ ("Kip", "Base", "Core", "Main", "InteractiveUtils") && pkg ∉ stdlib
  end
  # A package that the active project has, like the one that --project names, loads from there. Any other loads with
  # initial_pwd as the project context, and is installed there first (that's where @use PkgName installs packages).
  for pkg in pkgs
    load_pkg_dep!(pkg, install=false) || load_pkg_dep!(pkg, install=true)
  end
end

function manifest_pkg_uuid(dir::AbstractString, name::AbstractString)
  isempty(dir) && return nothing
  manifest = joinpath(dir, "Manifest.toml")
  isfile(manifest) || return nothing
  m = TOML.parsefile(manifest)
  deps = get(m, "deps", empty_deps)
  entries = get(deps, name, nothing)
  entries isa Vector && !isempty(entries) ? get(entries[1], "uuid", nothing) : nothing
end

"""
Load the Julia package `pkg`, which a file @uses, from the environments of
LOAD_PATH. With `install`, one that none of them has is added to `initial_pwd`
first under `PKG_LOCK`. False when it wasn't loaded because it isn't there.
"""
function load_pkg_dep!(pkg::String; install::Bool)
  if install
    uuid_str = something(manifest_pkg_uuid(initial_pwd, pkg), find_pkg_uuid(pkg), Some(nothing))
    isnothing(uuid_str) && return false
    pkg_id = Base.PkgId(Base.UUID(uuid_str), pkg)
    haskey(Base.loaded_modules, pkg_id) && return true
    # Load Pkg before acquiring PKG_LOCK to avoid AB-BA deadlock with Base.require_lock
    P = load_pkg()
    lock(PKG_LOCK) do
      with_project(initial_pwd) do
        if isnothing(Base.locate_package(pkg_id))
          buf = IOBuffer()
          try Base.invokelatest(P.add, pkg; io=buf) catch; end
        end
        ensure_load_path!(initial_pwd)
      end
    end
    # Load into parent so compilecache passes it as concrete_deps
    try apart(Base.require, pkg_id) catch; end
    return true
  end
  uuid_str = find_pkg_uuid(pkg)
  isnothing(uuid_str) && return false
  pkg_id = Base.PkgId(Base.UUID(uuid_str), pkg)
  haskey(Base.loaded_modules, pkg_id) && return true
  isnothing(Base.locate_package(pkg_id)) && return false
  # Load into parent so compilecache passes it as concrete_deps
  try apart(Base.require, pkg_id) catch; end
  true
end

const _registry_cache = Ref{Union{Nothing, Dict{String,String}}}(nothing)

"Look up a package UUID from uncompressed registries or Pkg.Registry"
function registry_uuid(name::String)
  cache = _registry_cache[]
  if isnothing(cache)
    cache = Dict{String,String}()
    for depot in DEPOT_PATH
      reg_dir = joinpath(depot, "registries")
      isdir(reg_dir) || continue
      for entry in readdir(reg_dir, join=true)
        reg_file = joinpath(entry, "Registry.toml")
        isfile(reg_file) || continue
        reg = TOML.parsefile(reg_file)
        for (uuid, info) in get(reg, "packages", Dict())
          cache[info["name"]] = uuid
        end
      end
    end
    _registry_cache[] = cache
  end
  uuid = get(cache, name, nothing)
  !isnothing(uuid) && return uuid
  # Fall back to Pkg.Registry for compressed registries (read-only, no side effects)
  try
    Reg = load_pkg().Registry
    for reg in Base.invokelatest(Reg.reachable_registries)
      for uuid in Base.invokelatest(Reg.uuids_from_name, reg, name)
        result = string(uuid)
        cache[name] = result
        return result
      end
    end
  catch
  end
  nothing
end

"""
Return `true` when the `.ji` cache at `ji_path` references source files
that no longer exist on disk. Julia's own staleness check triggers a
rebuild when source mtimes change — but if the `.ji` encodes a source
path that was since moved or removed (e.g. Kip regenerated its cache
wrapper under a new hash dir), Julia raises `Cannot locate source for X`
inside a precompile subprocess, a hard error we never get to catch.
Surfacing it here lets us invalidate the stale `.ji` before the
subprocess ever sees it.
"""
function cache_sources_missing(ji_path::String)
  try
    _, srcfiles = Base.cache_dependencies(ji_path)
    for src in srcfiles
      isfile(src) || return true
    end
    return false
  catch
    # Unreadable cache — treat as stale so we rebuild.
    return true
  end
end

"Return the first `.ji` in `pkg_id`'s cache dir whose sources exist and whose deps match loaded builds, or `nothing`."
function first_compatible_ji(pkg_id::Base.PkgId)
  cache_dir = Base.compilecache_dir(pkg_id)
  isdir(cache_dir) || return nothing
  for ji_path in cache_files(pkg_id, cache_dir)
    cache_sources_missing(ji_path) && continue
    apart(needs_other_build, ji_path)::Bool && continue
    return ji_path
  end
  nothing
end

"""Return `true` when `pkg_id`'s cache dir contains at least one compatible `.ji` file."""
has_valid_ji(pkg_id::Base.PkgId) = first_compatible_ji(pkg_id) !== nothing

"""
Delete any `.ji` (and its `.so`/`.dylib`/`.dSYM` siblings) under
`pkg_id`'s cache dir whose recorded source paths are no longer present.
Must be called while holding `with_cache_lock(pkg_id)`.
"""
function invalidate_stale_cache!(pkg_id::Base.PkgId)
  cache_dir = Base.compilecache_dir(pkg_id)
  isdir(cache_dir) || return
  for name in readdir(cache_dir)
    endswith(name, ".ji") || continue
    ji_path = joinpath(cache_dir, name)
    cache_sources_missing(ji_path) || continue
    stem = ji_path[1:end-3]
    rm(ji_path, force=true)
    for suffix in (".so", ".dylib", ".dll")
      p = stem * suffix
      isfile(p) && rm(p, force=true)
    end
    dsym = stem * ".dylib.dSYM"
    isdir(dsym) && rm(dsym, recursive=true, force=true)
  end
end

"""
Pre-compile all @use path deps (recursively) so their cache dirs are on LOAD_PATH
and their .ji files exist before we compile the parent module.
Returns list of cache dirs added to LOAD_PATH.
"""
function precompile_deps!(path::String; visited::Set{String}=Set{String}(), memo::Dict{String,String}=Dict{String,String}())
  path in visited && return String[]
  push!(visited, path)
  dirs = String[]
  source = read(path, String)
  base = dirname(path)
  for (dep_path, _dep_name) in find_use_deps(source, base)
    # Recursively pre-compile this dep's deps first
    append!(dirs, precompile_deps!(dep_path; visited, memo))
    # Use pkgname(dep_path) for a consistent cache name regardless of how
    # the file was referenced (git hash, relative path, etc.)
    dep_source = read(dep_path, String)
    (; hash, cache_name, pkg_id) = cache_identity(dep_path, pkgname(dep_path); source=dep_source, memo)
    pkg_dir = joinpath(cache, hash)
    dep_file_dep_info = collect_file_dep_info(dep_source, dirname(dep_path); memo)
    create_cache_package(dep_path, hash, cache_name, dep_source; file_deps=dep_file_dep_info, memo)
    if pkg_dir ∉ LOAD_PATH
      pushfirst!(LOAD_PATH, pkg_dir)
      push!(dirs, pkg_dir)
    end
    # Ensure a compatible .ji exists so the parent's compilecache subprocess can
    # find it, without loading the module (which would cause duplicate loads).
    if !Base.generating_output() && !has_valid_ji(pkg_id)
      try
        ensure_compiled!(dep_path; visited, memo)
      catch
        # Compilation failed; parent will also fail or fall back
      end
    end
  end
  dirs
end

"Show what the subprocess that compiles `src_path` will see"
function debug_deps(src_path, cache_name)
  wrapper_content = read(src_path, String)
  for line in split(wrapper_content, "\n")
    m = match(r"Base\.require\(Base\.PkgId\(Base\.UUID\(\"([^\"]+)\"\), \"([^\"]+)\"\)\)", line)
    isnothing(m) && continue
    dep_uuid, dep_name = m[1], m[2]
    dep_pkg_id = Base.PkgId(Base.UUID(dep_uuid), dep_name)
    on_lp = any(p -> begin
      expanded = Base.load_path_expand(p)
      expanded !== nothing && isfile(joinpath(dirname(expanded), "Project.toml")) &&
        get(TOML.parsefile(joinpath(dirname(expanded), "Project.toml")), "name", "") == dep_name
    end, LOAD_PATH)
    lp = Base.locate_package(dep_pkg_id)
    @debug "compilecache dep check" cache_name dep_name on_load_path=on_lp locate=lp loaded=haskey(Base.loaded_modules, dep_pkg_id)
  end
end

"""Compile a file's cache .ji without loading the module into the process.
Used by precompile_deps! to ensure .ji files exist for the parent's
compilecache subprocess without causing duplicate module loads at runtime."""
function ensure_compiled!(path::String, name::String=pkgname(path); visited::Set{String}=Set{String}(), memo::Dict{String,String}=Dict{String,String}())
  source = read(path, String)
  (; hash, cache_name, pkg_id) = cache_identity(path, name; source, memo)
  nocompile_marker = joinpath(cache, hash, ".noprecompile")
  marked(nocompile_marker) && return

  # Fast unlocked check: already compiled with a compatible cache
  has_valid_ji(pkg_id) && return

  # Recursively ensure deps are compiled first (never while holding pkg_id's lock)
  precompile_deps!(path; visited, memo)

  # Ensure cache package wrapper exists atomically
  pkg_dir = joinpath(cache, hash)
  file_dep_info = collect_file_dep_info(source, dirname(path); memo)
  create_cache_package(path, hash, cache_name, source; file_deps=file_dep_info, memo)
  if pkg_dir ∉ LOAD_PATH
    pushfirst!(LOAD_PATH, pkg_dir)
  end

  with_cache_lock(pkg_id) do
    marked(nocompile_marker) && return
    invalidate_stale_cache!(pkg_id)
    has_valid_ji(pkg_id) && return

    # Compile only — don't load
    src_path = joinpath(pkg_dir, "src", "$cache_name.jl")
    # This reads a file for each entry of LOAD_PATH, so it only runs when debug messages are on
    haskey(ENV, "JULIA_DEBUG") && apart(debug_deps, src_path, cache_name)
    old_auto = get(ENV, "JULIA_PKG_PRECOMPILE_AUTO", nothing)
    old_git_prompt = get(ENV, "GIT_TERMINAL_PROMPT", nothing)
    ENV["JULIA_PKG_PRECOMPILE_AUTO"] = "0"
    ENV["GIT_TERMINAL_PROMPT"] = "0"
    try
      result = apart(Base.compilecache, pkg_id, src_path; cacheflags=cache_flags())
      if result isa Core.PrecompilableError
        atomic_write_if_changed(nocompile_marker, sprint(showerror, result))
      end
    finally
      if isnothing(old_auto)
        delete!(ENV, "JULIA_PKG_PRECOMPILE_AUTO")
      else
        ENV["JULIA_PKG_PRECOMPILE_AUTO"] = old_auto
      end
      if isnothing(old_git_prompt)
        delete!(ENV, "GIT_TERMINAL_PROMPT")
      else
        ENV["GIT_TERMINAL_PROMPT"] = old_git_prompt
      end
    end
  end
end

"Look up a package's UUID from loaded modules, stdlib, the environment manifest, or the registry"
function find_pkg_uuid(name::String)
  haskey(stdlib_uuids, name) && return stdlib_uuids[name]
  for (pkgid, _) in Base.loaded_modules
    pkgid.name == name && !isnothing(pkgid.uuid) && return string(pkgid.uuid)
  end
  manifest = joinpath(dirname(Base.active_project()), "Manifest.toml")
  if isfile(manifest)
    m = TOML.parsefile(manifest)
    deps = get(m, "deps", Dict())
    if haskey(deps, name) && !isempty(deps[name])
      return deps[name][1]["uuid"]
    end
  end
  # Search registries via direct TOML reads
  uuid = registry_uuid(name)
  !isnothing(uuid) && return uuid
  nothing
end

"Create a synthetic package for compilecache"
function create_cache_package(path::String, hash::String, name::String, source::String=read(path, String); file_deps::AbstractVector=Tuple{String,String,String}[], output_dir::Union{String,Nothing}=nothing, memo::Dict{String,String}=Dict{String,String}())
  pkg_dir = joinpath(something(output_dir, cache), hash)
  src_dir = joinpath(pkg_dir, "src")
  mkpath(src_dir)
  uuid = deterministic_uuid(hash)
  use_pkgs = find_use_packages(source)
  has_kip_macros = occursin(r"@use\b|@dirname\b", source)

  # Build [deps] section with UUIDs for any Julia packages referenced by @use
  deps_toml = ""
  if !isempty(use_pkgs)
    deps_lines = String[]
    for pkg in use_pkgs
      pkg_uuid = find_pkg_uuid(pkg)
      !isnothing(pkg_uuid) && push!(deps_lines, "$pkg = \"$pkg_uuid\"")
    end
    if !isempty(deps_lines)
      deps_toml = "\n[deps]\n" * join(deps_lines, "\n") * "\n"
    end
  end

  atomic_write_if_changed(joinpath(pkg_dir, "Project.toml"), """
  name = "$name"
  uuid = "$uuid"
  $deps_toml""")

  # Build Base.require lines for all deps
  require_lines = String[]

  # Julia package deps
  for pkg in use_pkgs
    pkg ∈ ("Kip", "Base", "Core", "Main") && continue
    pkg_uuid = find_pkg_uuid(pkg)
    !isnothing(pkg_uuid) && push!(require_lines,
      "Base.require(Base.PkgId(Base.UUID(\"$pkg_uuid\"), \"$pkg\"))")
  end

  # Kip file deps
  for dep in file_deps
    dep_path, dep_cache_name = dep[1], dep[2]
    dep_hash = length(dep) >= 3 ? dep[3] : cache_key(dep_path; memo)
    dep_uuid = deterministic_uuid(dep_hash)
    push!(require_lines,
      "Base.require(Base.PkgId(Base.UUID(\"$dep_uuid\"), \"$dep_cache_name\"))")
  end

  require_block = join(require_lines, "\n")

  # Generate wrapper source atomically (no-op if unchanged)
  wrapper_src = if has_kip_macros
    """
    module $name
    const Kip = Base.require(Base.PkgId(Base.UUID("$kip_uuid"), "Kip"))
    const var"@use" = getfield(Kip, Symbol("@use"))
    const var"@dirname" = getfield(Kip, Symbol("@dirname"))
    const require = getfield(Kip, :require)
    $require_block
    Base.include(@__MODULE__, $(repr(path)))
    end
    """
  else
    """
    module $name
    $require_block
    Base.include(@__MODULE__, $(repr(path)))
    end
    """
  end
  atomic_write_if_changed(joinpath(src_dir, "$name.jl"), wrapper_src)

  (pkg_dir, Base.PkgId(uuid, name))
end

"True if `text`, from a compile that failed, names a fault in the file's own code. Such a file can't be compiled until it changes."
lasting(text) = occursin("breaks incremental compilation", text) || occursin("Evaluation into", text) || occursin("overwritten in", text) || occursin("Method overwriting", text)

"""
True if the marker file at `path` still tells Kip not to compile its file. A
marker that names a fault in the file's own code lasts until the file changes.
Any other marker is from a compile that failed for a reason outside the file.
One cause is a second program that compiles Kip, or a file that this one uses,
at the same moment. That kind lasts ten minutes, and then Kip tries the compile
again. Without the limit, one bad moment made a file, and every file that uses
it, load from source in every later program.
"""
marked(path) = isfile(path) && (lasting(read(path, String)) || time() - mtime(path) < 600)

"""
The `.ji` files in `cache_dir`, the one this Julia setup would write first.
The name of a file says which setup wrote it (the project, the flags and the
CPU target), so the others come from other projects or other flags.
"""
function cache_files(pkg_id::Base.PkgId, cache_dir::String)
  files = [joinpath(cache_dir, f) for f in readdir(cache_dir) if endswith(f, ".ji")]
  length(files) > 1 || return files
  own = own_cache_filename(pkg_id, first(files))
  sort!(files, by = f -> basename(f) != own)
end

"The `.ji` filename that this Julia setup would write for `pkg_id` with the preferences in `ji_path`, or \"\"."
function own_cache_filename(pkg_id::Base.PkgId, ji_path::String)
  try
    basename(Base.compilecache_path(pkg_id, Base.preferences_blob(ji_path); flags=cache_flags()))
  catch
    ""
  end
end

"""
Try to load a compatible `.ji` for `pkg_id` from `cache_dir`. When `remove_on_fail`
is true (only safe while holding `with_cache_lock(pkg_id)`), a corrupt `.ji`
belonging to this setup is removed; other setups' `.ji` files are left intact.
"""
function try_load_cached(pkg_id::Base.PkgId, cache_dir::String, path::String; remove_on_fail::Bool=false)
  isdir(cache_dir) || return nothing
  for ji_path in cache_files(pkg_id, cache_dir)
    cache_sources_missing(ji_path) && continue
    # The folder holds a file for each Julia setup that compiled this module,
    # and another setup's file can need other builds of modules this program
    # has loaded already. _require_from_serialized would load second copies of
    # them. Leave that file for its own setup and try the next.
    apart(needs_other_build, ji_path)::Bool && continue
    ocache = Base.ocachefile_from_cachefile(ji_path)
    ocache_path = isfile(ocache) ? ocache : nothing
    try
      return apart(Base._require_from_serialized, pkg_id, ji_path, ocache_path, path)::Module
    catch
      if remove_on_fail
        own = own_cache_filename(pkg_id, ji_path)
        if isempty(own) || basename(ji_path) == own
          rm(ji_path, force=true)
          !isnothing(ocache_path) && rm(ocache_path, force=true)
        end
      end
    end
  end
  nothing
end

"""
Whether loading the compiled file `ji` would load a second copy of a module that
this program has loaded already. A compiled file names the build of each module
it was compiled against, and `Base._require_from_serialized` loads exactly those
builds. Julia's own loader rejects such a file, but it doesn't check the files
Kip passes to `_require_from_serialized`. A module that isn't loaded yet is
checked the same way, through the file that holds the build `ji` names.
"""
function needs_other_build(ji::String, seen::Dict{String,Bool}=Dict{String,Bool}())
  haskey(seen, ji) && return seen[ji]
  seen[ji] = false
  seen[ji] = try
    any(cache_deps(ji)) do (key, build)
      loaded = get(Base.loaded_modules, key, nothing)
      loaded isa Module && return Base.module_build_id(loaded) != build
      file = file_with_build(key, build)
      file !== nothing && needs_other_build(file, seen)
    end
  catch
    false # a file this can't read goes to the loader, as before
  end
end

"The build of each module that the compiled file `ji` was compiled against."
function cache_deps(ji::String)
  open(ji) do io
    iszero(Base.isvalid_cache_header(io)) && return Pair{Base.PkgId,UInt128}[]
    Base.parse_cache_header(io, ji)[3]
  end
end

"The compiled file that holds build `build` of the module `key`, if there is one."
function file_with_build(key::Base.PkgId, build::UInt128)
  for file in Base.find_all_in_cache_path(key)
    found = open(file) do io
      checksum = Base.isvalid_cache_header(io)
      iszero(checksum) && return false
      id = first(Base.parse_cache_header(io, file)[1])
      (UInt128(checksum) << 64) | (id.second % UInt64) == build
    end
    found && return file
  end
  nothing
end

"Try to load a module from the compile cache"
function load_from_cache(path::String, name::String)
  source = read(path, String)
  memo = Dict{String,String}()
  (; hash, cache_name, pkg_id) = cache_identity(path, name; source, memo)

  nocompile_marker = joinpath(cache, hash, ".noprecompile")

  # If this module was already loaded as a transitive dependency of another module
  # (e.g. BitSet loaded Enum via _require_from_serialized), return it directly
  if haskey(Base.loaded_modules, pkg_id)
    return Base.loaded_modules[pkg_id]
  end

  # A previous load already determined this module opts out of precompilation
  # (e.g. a precompile opt-out, or it evals into a closed module). The marker is
  # keyed by cache_key, so editing the file invalidates it automatically. Skip
  # the doomed compilecache subprocess and signal include-fallback (return nothing).
  marked(nocompile_marker) && return nothing

  # Ensure initial_pwd is on LOAD_PATH — this is where @use PkgName installs
  # packages, and the compilecache subprocess needs to locate them there
  if initial_pwd ∉ LOAD_PATH
    pushfirst!(LOAD_PATH, initial_pwd)
  end

  # Ensure Julia package deps are loaded in the parent process before compilation
  ensure_pkg_deps_loaded!(path)

  # Ensure deps' cache dirs are on LOAD_PATH before loading from cache
  # (needed for _require_from_serialized to locate dependency modules)
  dep_dirs = precompile_deps!(path; memo)

  # Ensure the synthetic wrapper package exists (atomic no-op if unchanged)
  file_dep_info = collect_file_dep_info(source, dirname(path); memo)
  pkg_dir, pkg_id = create_cache_package(path, hash, cache_name, source; file_deps=file_dep_info, memo)
  if pkg_dir ∉ LOAD_PATH
    pushfirst!(LOAD_PATH, pkg_dir)
    push!(dep_dirs, pkg_dir)
  end

  # Fast unlocked path for warm caches: read-only, never deletes anything on failure
  cache_dir = Base.compilecache_dir(pkg_id)
  mod = try_load_cached(pkg_id, cache_dir, path; remove_on_fail=false)
  mod !== nothing && return mod

  # Slow path: serialize cache cleanup, compilation, and initial load across processes
  with_cache_lock(pkg_id) do
    if haskey(Base.loaded_modules, pkg_id)
      return Base.loaded_modules[pkg_id]
    end
    marked(nocompile_marker) && return nothing

    invalidate_stale_cache!(pkg_id)

    # Another process may have just finished compiling while we waited for the lock
    mod = try_load_cached(pkg_id, cache_dir, path; remove_on_fail=true)
    mod !== nothing && return mod

    src_path = joinpath(pkg_dir, "src", "$cache_name.jl")
    # Suppress Pkg auto-precompilation noise and git credential prompts in the compilecache subprocess
    old_auto = get(ENV, "JULIA_PKG_PRECOMPILE_AUTO", nothing)
    old_git_prompt = get(ENV, "GIT_TERMINAL_PROMPT", nothing)
    ENV["JULIA_PKG_PRECOMPILE_AUTO"] = "0"
    ENV["GIT_TERMINAL_PROMPT"] = "0"
    stderr_buf = IOBuffer()
    try
      result = apart(Base.compilecache, pkg_id, src_path, stderr_buf; cacheflags=cache_flags())
      # Print any non-error stderr output (warnings, etc.)
      stderr_output = String(take!(stderr_buf))
      isempty(stderr_output) || print(stderr, stderr_output)
      # compilecache *returns* a PrecompilableError (rather than throwing) when the
      # precompile subprocess exits 125 — the module opted out of precompilation
      # or pulls in a non-precompilable dep. Record it so later loads skip straight to
      # include-fallback, and signal that fallback now (return nothing) instead of
      # destructuring the error into (ji_path, ocache_path).
      if result isa Core.PrecompilableError
        atomic_write_if_changed(nocompile_marker, sprint(showerror, result))
        return nothing
      end
      ji_path, ocache_path = result
      return apart(Base._require_from_serialized, pkg_id, ji_path, ocache_path, src_path)::Module
    catch e
      # Only mark as non-precompilable for errors that indicate the module
      # is fundamentally incompatible (e.g. eval into closed module, method overwrites)
      stderr_output = String(take!(stderr_buf))
      isempty(stderr_output) || print(stderr, stderr_output)
      err_str = apart(error_text, e, stderr_output)::String
      # Structural opt-outs that make the module fundamentally non-precompilable.
      # "breaks incremental compilation" is Julia 1.12's wording for evaluating into
      # / creating globals in a closed module; the older phrasings are kept for
      # compatibility. Recording the marker lets later loads skip the doomed compile.
      if lasting(err_str)
        atomic_write_if_changed(nocompile_marker, err_str)
      end
      rethrow()
    finally
      if isnothing(old_auto)
        delete!(ENV, "JULIA_PKG_PRECOMPILE_AUTO")
      else
        ENV["JULIA_PKG_PRECOMPILE_AUTO"] = old_auto
      end
      if isnothing(old_git_prompt)
        delete!(ENV, "GIT_TERMINAL_PROMPT")
      else
        ENV["GIT_TERMINAL_PROMPT"] = old_git_prompt
      end
    end
  end
end

"What the error `e` says, and then what the compile wrote to stderr"
error_text(e, stderr_output) = string(try sprint(showerror, e) catch; string(e) end, "\n", stderr_output)

# Functions whose first argument gets mutated. A top-level call to one of these
# on an @use-imported binding is a cross-module side effect (see below).
const MUTATOR_FNS = Set([:push!, :pushfirst!, :append!, :prepend!, :insert!, :splice!,
  :delete!, :deleteat!, :pop!, :popfirst!, :empty!, :setindex!, :merge!, :mergewith!,
  :setfield!, :setproperty!, :copyto!, :fill!, :resize!, :union!, :intersect!, :setdiff!])

# The root symbol a mutation lands on: `X[] = f` and `X.seams.a = f` both root at `X`.
_base_symbol(ex) = ex isa Symbol ? ex :
  (ex isa Expr && ex.head in (:., :ref, :curly) && !isempty(ex.args)) ? _base_symbol(ex.args[1]) :
  nothing

# Every Symbol that an @use macrocall's argument list could bind into the module.
# Overcollection is deliberate — the cost of a false positive is only that the
# file loads by include (always-correct semantics), never a wrong load.
function _collect_use_names!(names::Set{Symbol}, ex)
  if ex isa Symbol
    push!(names, ex)
  elseif ex isa Expr && ex.head != :...   # a splat (`exports...`) binds unknowable names
    for a in ex.args
      a isa AbstractString && continue
      _collect_use_names!(names, a)
    end
  end
  names
end

# Statement blocks whose contents still execute at module top level.
const _TOPLEVEL_BLOCKS = Set([:toplevel, :block, :if, :elseif, :for, :while, :let, :try])

"""
Find a top-level statement in `path` that mutates state owned by ANOTHER module
(a binding imported via `@use`) — e.g. filling a seam: `PARTY_MERGE[] = handler`,
`HANDLERS["x"] = f`, `push!(REGISTRY, r)`. Returns a short description, or
`nothing` when the file has no such statement.

Why it matters: those mutations run during a precompile subprocess but are NOT
serialized into the `.ji` — Julia caches the compiled module's own state, not
its writes to other packages' globals. A file like this loads "successfully"
from a cache with every seam it filled silently unset. The only correct load
for it (short of moving the mutations into `__init__`) is include, every time.

Memoized per path for the life of the process (files are assumed stable within
a session, same as the `modules` registry).
"""
function toplevel_foreign_mutation(path::String)
  get!(_foreign_mut_cache, path) do
    source = try read(path, String) catch; return nothing end
    ast = try Meta.parseall(source; filename=path) catch; return nothing end
    ast isa Expr || return nothing
    imported = Set{Symbol}()
    _scan_use!(imported, ast)
    isempty(imported) && return nothing
    _find_foreign_mutation(ast, imported)
  end
end
const _foreign_mut_cache = Dict{String,Union{Nothing,String}}()

_scan_use!(imported, ex) = begin
  ex isa Expr || return
  if ex.head == :macrocall && !isempty(ex.args) && ex.args[1] == Symbol("@use")
    for a in ex.args[2:end]
      a isa LineNumberNode && continue
      _collect_use_names!(imported, a)
    end
  elseif ex.head in _TOPLEVEL_BLOCKS
    foreach(a -> _scan_use!(imported, a), ex.args)
  end
end

function _find_foreign_mutation(ex, imported; line::Int=0)
  ex isa Expr || return nothing
  if ex.head in _TOPLEVEL_BLOCKS
    for a in ex.args
      a isa LineNumberNode && (line = a.line; continue)
      found = _find_foreign_mutation(a, imported; line)
      found === nothing || return found
    end
    return nothing
  end
  if ex.head in (:(=), Symbol(".=")) && ex.args[1] isa Expr && ex.args[1].head in (:ref, :.)
    b = _base_symbol(ex.args[1])
    b in imported && return "$(b) is assigned into at top level (line $(line))"
  end
  if ex.head == :call && length(ex.args) >= 2
    callee = ex.args[1] isa Expr && ex.args[1].head == :. ? _last_symbol(ex.args[1]) : ex.args[1]
    if callee in MUTATOR_FNS
      b = _base_symbol(ex.args[2])
      b in imported && return "$(callee)($(b), …) mutates it at top level (line $(line))"
    end
  end
  nothing
end

_last_symbol(ex) = ex isa Symbol ? ex :
  ex isa QuoteNode ? _last_symbol(ex.value) :
  ex isa Expr && !isempty(ex.args) ? _last_symbol(ex.args[end]) : nothing

"""
Return `true` when `path` — or any transitive @use-file dep — must be loaded by
include rather than from a compile cache, either because it already WAS
include-fallback-loaded (see `fallback_paths`), or because its top level
mutates another module's state (`toplevel_foreign_mutation`; those writes are
discarded by cache loads, so a cache is never a faithful copy of it). When a
dep lives in that set, loading the parent from a cache would bind it to the
precompiled copy of that dep — a different `Module` object with different
struct identities (or silently-unset seams) than what sibling callers see.
Coordinating a matching fallback keeps every file's `@use` chain anchored to
the same set of types and the same effect-carrying module instances.
"""
function has_fallback_dep(path::String; visited::Set{String}=Set{String}())
  path in visited && return false
  push!(visited, path)
  path in fallback_paths && return true
  mut = toplevel_foreign_mutation(path)
  if mut !== nothing
    @debug "loading $path by include: $mut — cross-module writes don't survive precompilation (move them into __init__() to make this file cacheable)"
    return true
  end
  source = try read(path, String) catch; return false end
  base = dirname(path)
  for (dep_path, _) in find_use_deps(source, base)
    has_fallback_dep(dep_path; visited) && return true
  end
  false
end

warn_fallback(path, e) = @warn "Cache compilation failed for $path, falling back to include" exception=e

"""
Load a module with stable identity — paths are normalized via `realpath` so
repeated calls to the same file always return the exact same Module (`===`).
"""
function load_module(path)
  path = realpath(path)
  name = pkgname(path)
  haskey(modules, path) && return modules[path]
  # If any transitive @use-dep was include-fallback-loaded, a successful
  # cache load here would fork module identity with the rest of the graph.
  # Skip straight to include-fallback so everything shares types.
  frozen = haskey(ENV, "KIP_FROZEN")
  skip_cache = frozen || (!Base.generating_output() && has_fallback_dep(path))
  mod = if skip_cache
    nothing
  else
    try
      load_from_cache(path, name)
    catch e
      # Inside a compilecache subprocess, don't fall back to get_module+include
      # because creating anonymous modules breaks incremental compilation
      !frozen && Base.generating_output() && rethrow()
      apart(warn_fallback, path, e)
      nothing
    end
  end
  if isnothing(mod)
    # Inside a compilecache subprocess, we can't fall back to get_module+include
    # because creating anonymous modules via eval breaks incremental compilation
    !frozen && Base.generating_output() && error("Cannot precompile $path: cache compilation failed or was skipped")
    mod = get_module(path, name)
    Base.include(mod, path)
    Base.invokelatest() do
      isdefined(mod, :__init__) && mod.__init__()
    end
    push!(fallback_paths, path)
    make_root!(mod)
  else
    Base.register_root_module(mod)
  end
  modules[path] = mod
  mod
end

"""
Import objects from another file by name

```julia
@use "./user" User Address
```

The above code will import `User` and `Address` from the file `./user.jl`. If
you want to use a different name for one of these variables to what they are
named in there own file you can do this by:

```julia
@use "./user" User => Person
```

To refer to the `Module` object of the file being required:

```julia
@use "./user" => UserModule
```

To load all exported variables verbatim:

```julia
@use "./user" exports...
```

To load a module from github:

```julia
@use "github.com/jkroso/Emitter.jl" emit
```

To load submodules there is a convenient syntax available

```julia
@use "github.com/jkroso/Units.jl" ton [
  "./Imperial" ft
  "./Money" USD
]
```

To load a registerd Julia package

```
@use SQLite: DBInterface
```
"""
macro use(first, rest...)
  if (@capture(first, pkg_Symbol)
   || @capture(first, pkg_Symbol:_)
   || @capture(first, (pkg_Symbol:_,__))
   || @capture(first, (pkg_Symbol...))
   || @capture(first, ((pkg_Symbol._)...))
   || @capture(first, pkg_Symbol._))
    str = replace(repr(first), r"#= [^=]* =#" => "", "()" => "")
    str = replace(str, r"^:\({0,2}([^\)]+)\){0,2}$" => s"import \1")
    str = replace(str, r"^import (.*)\.{3}$" => s"using \1")
    if length(rest) >= 2 && rest[1] === :as && rest[2] isa Symbol
      str *= " as $(rest[2])"
    end
    import_expr = Meta.parse(str)
    return quote
      if !Base.generating_output()
        Kip.ensure_load_path!(Kip.initial_pwd)
        if isnothing(Base.identify_package($(string(pkg))))
          Kip.install_pkg!($(string(pkg)))
        end
      end
      $(import_expr)
    end
  end
  # Capture the source directory at macro expansion time so that require calls
  # embedded in generated code (e.g. inside __init__) resolve relative paths
  # correctly even after the include context has ended.
  _src = string(__source__.file)
  _base = if _src ∉ ("", "none") && isfile(_src)
    dirname(realpath(_src))
  else
    source_dir()
  end
  splatall = false
  if @capture(first, path_ => name_)
    name = esc(name)
  elseif @capture(first, path_...)
    splatall = true
    name = Symbol(path)
  else
    @assert @capture(first, path_)
    isempty(rest) && return :(require($path, $_base))
    name = Symbol(path)
  end
  names = collect(Any, rest) # make array
  if splatall
    m = require(path)
    mn = nameof(m)
    append!(names, filter(Base.names(m)) do name
      name == mn && return false
      !occursin(r"^(?:[#⭒]|eval|include$)|/", String(name))
    end)
  end
  exprs = []
  for n in names
    if Meta.isexpr(n, :macrocall)
      # support importing macros
      append!(names, n.args)
    elseif @capture(n, splat_...)
      m = require(path)
      if splat == :exports
        mn = nameof(m)
        append!(names, filter(n -> n != mn, Base.names(m)))
      else
        for n in Base.names(getfield(m, splat), all=true)
          n == splat || occursin(r"^(?:[#⭒]|eval$)|/", String(n)) && continue
          push!(exprs, :(const $(esc(n)) = getfield(getfield($name, $(QuoteNode(splat))), $(QuoteNode(n)))))
        end
      end
    elseif @capture(n, from_ => to_)
      # support renaming variables as they are imported
      push!(exprs, :(const $(esc(to)) = $name.$from))
    elseif inbrackets(n)
      for row in tovcat(n).args
        relpath, rest = (row.args[1], row.args[2:end])
        firstarg = if @capture(relpath, p_ => n_)
          :($(normpath(path, p)) => $n)
        else
          normpath(path, relpath)
        end
        push!(exprs, esc(macroexpand(__module__, Expr(:macrocall, getfield(Kip, Symbol("@use")), __source__, firstarg, rest...))))
      end
    elseif n isa LineNumberNode
    else
      @assert n isa Symbol "Expected a Symbol, got $(repr(n))"
      push!(exprs, :(const $(esc(n)) = $name.$n))
    end
  end
  if isempty(exprs)
    Meta.isexpr(name, :escape) ? :(const $name = require($path, $_base)) : :(require($path, $_base))
  elseif all(inbrackets, names) # all submodules
    quote $(exprs...) end
  else
    quote
      const $name = require($path, $_base)
      $(exprs...)
      $name
    end
  end
end

const empty_deps = Dict{String,Any}()

installed(pkg) = begin
  pkg in stdlib && return true
  file = joinpath(initial_pwd, "Project.toml")
  ispath(file) || return false
  haskey(get(TOML.parsefile(file), "deps", empty_deps), pkg)
end

inbrackets(expr) = Meta.isexpr(expr, :vcat) || Meta.isexpr(expr, :hcat) || Meta.isexpr(expr, :vect)
tovcat(n) =
  if Meta.isexpr(n, :hcat) || Meta.isexpr(n, :vect)
    Expr(:vcat, Expr(:row, n.args...))
  else
    Expr(:vcat, map(torow, n.args)...)
  end
torow(n) = Meta.isexpr(n, :row) ? n : Expr(:row, n)

include("./bundle.jl")

# Compile the usual paths while Kip itself is compiled. Without this, each
# program compiles `require` and `@use` again when it starts.
if Base.generating_output()
  for ex in (:(@use "./a"), :(@use "./a" b), :(@use "./a" => A b c), :(@use "./a" => A),
             :(@use "github.com/a/b.jl" c), :(@use "github.com/a/b.jl/c" d => e @f),
             :(@use A), :(@use A: b, c), :(@use A.b), :(@use A...))
    try macroexpand(@__MODULE__, ex) catch end
  end
  precompile(require, (String, String))
  precompile(require, (String,))
  precompile(load_module, (String,))
  precompile(load_from_cache, (String, String))
  precompile(ensure_compiled!, (String,))
  precompile(getrepo, (SubString{String}, SubString{String}))
  for tag in (Nothing, SubString{String})
    precompile(checkout, (LibGit2.GitRepo, SubString{String}, SubString{String}, tag))
    precompile(checkout_repo, (LibGit2.GitRepo, SubString{String}, SubString{String}, tag))
    precompile(require_package, (LibGit2.GitRepo, String, String, tag))
  end
  precompile(error_text, (Any, String))
  precompile(warn_fallback, (String, Any))
end

export @use, @dirname, compile

end # end of module
