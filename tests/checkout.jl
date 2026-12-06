using Test, LibGit2
pushfirst!(LOAD_PATH, joinpath(@__DIR__, ".."))
using Kip

me() = LibGit2.Signature("Kip", "kip@example.com", round(Int, time()), 0)

# A repository with one file and one commit
function repository(dir)
  repo = LibGit2.init(dir)
  write(joinpath(dir, "main.jl"), "x = 1\n")
  LibGit2.add!(repo, "main.jl")
  LibGit2.commit(repo, "first"; author=me(), committer=me())
  repo
end

@testset "checkout" begin
  # Snapshots go into a folder of their own, not into ~/.kip/refs
  refs, repos = Kip.refs, Kip.repos
  Core.eval(Kip, :(refs = $(mktempdir())))
  name = ("kip-test", "Checkout.jl", nothing)
  try
    @testset "a package keeps its folder when its repository changes" begin
      dir = mktempdir()
      repo = repository(dir)
      folder = Kip.checkout(repo, name...)
      # A repository with nothing to commit is loaded from a snapshot of its commit
      @test startswith(folder, Kip.refs)
      @test read(joinpath(folder, "main.jl"), String) == "x = 1\n"
      # An edit makes the repository dirty, so a first load now would come from its working tree
      write(joinpath(dir, "main.jl"), "x = 2\n")
      @test Kip.checkout_repo(repo, name...) != folder
      # But this program already has the package, so it stays with the copy it has
      @test Kip.checkout(repo, name...) == folder
    end

    @testset "a package first loaded from its working tree stays there after a commit" begin
      empty!(Kip.checkouts)
      dir = mktempdir()
      repo = repository(dir)
      write(joinpath(dir, "main.jl"), "x = 2\n")
      folder = Kip.checkout(repo, name...)
      @test !startswith(folder, Kip.refs)
      LibGit2.add!(repo, "main.jl")
      LibGit2.commit(repo, "second"; author=me(), committer=me())
      @test startswith(Kip.checkout_repo(repo, name...), Kip.refs)
      @test Kip.checkout(repo, name...) == folder
    end

    # A new repository has no commit to make a snapshot of, so its files are used as they are
    @testset "a repository with no commits loads from its working tree" begin
      empty!(Kip.checkouts)
      dir = mktempdir()
      LibGit2.init(dir)
      write(joinpath(dir, "main.jl"), "x = 1\n")
      repo = LibGit2.GitRepo(dir)
      @test Kip.checkout(repo, name...) == LibGit2.path(repo)
    end

    # Hot reload watches the files that a program loaded, and never a snapshot's.
    # So with KIP_WORKTREE a repository with nothing to commit loads from its
    # working tree too, and a save there reaches the program.
    @testset "with KIP_WORKTREE a clean repository loads from its working tree" begin
      empty!(Kip.checkouts)
      dir = mktempdir()
      repo = repository(dir)
      withenv("KIP_WORKTREE" => "1") do
        @test Kip.checkout(repo, name...) == LibGit2.path(repo)
        # Asking for the commit that's checked out is the same
        @test Kip.checkout_repo(repo, name[1:2]..., Kip.head_name(repo)) == LibGit2.path(repo)
      end
      @test startswith(Kip.checkout_repo(repo, name...), Kip.refs)
    end

    # An app that was built ahead of time has the folders from its build. It
    # gives `repos` a new value when it starts, or its `__init__` runs.
    @testset "a package is looked for again when `repos` changes" begin
      empty!(Kip.checkouts)
      dir = mktempdir()
      repo = repository(dir)
      folder = Kip.checkout(repo, name...)
      write(joinpath(dir, "main.jl"), "x = 2\n")
      Core.eval(Kip, :(repos = $(mktempdir())))
      @test Kip.checkout(repo, name...) != folder
    end

    @testset "a program starts with no folders" begin
      @test !isempty(Kip.checkouts)
      home = get(ENV, "KIP_DIR", nothing)
      Kip.__init__()
      @test isempty(Kip.checkouts)
      @test Kip.home == something(home, joinpath(homedir(), ".kip"))
    end
  finally
    empty!(Kip.checkouts)
    Core.eval(Kip, :(refs = $refs; repos = $repos))
  end
end

@testset "update leaves a linked package alone" begin
  dir = mktempdir()
  repos = joinpath(dir, "repos")
  repository(joinpath(repos, "kip-test", "Cloned.jl"))
  # A package that you're writing, which `link` links to your own folder of it
  mine = joinpath(dir, "work", "Mine.jl")
  repository(mine)
  symlink(mine, joinpath(repos, "kip-test", "Mine.jl"))
  @test Kip.gitrepos(repos) == [joinpath(repos, "kip-test", "Cloned.jl")]
end

@testset "fallback_repos" begin
  refs, repos, fallbacks = Kip.refs, Kip.repos, copy(Kip.fallback_repos)
  dir = mktempdir()
  primary = joinpath(dir, "extensions")
  bundled = joinpath(dir, "source")
  mkpath(joinpath(bundled, "kip-test", "Bundled.jl"))
  write(joinpath(bundled, "kip-test", "Bundled.jl", "main.jl"), "const v = :bundled\n")
  mkpath(joinpath(bundled, "kip-test", "Both.jl"))
  write(joinpath(bundled, "kip-test", "Both.jl", "main.jl"), "const v = :bundled\n")
  mkpath(joinpath(primary, "kip-test", "Both.jl"))
  write(joinpath(primary, "kip-test", "Both.jl", "main.jl"), "const v = :primary\n")
  try
    empty!(Kip.checkouts)
    Core.eval(Kip, :(refs = $(joinpath(dir, "refs")); repos = $primary; fallback_repos = [$bundled]))
    @test Kip.hasrepo("kip-test", "Bundled.jl")
    @test Kip.hasrepo("kip-test", "Both.jl")
    @test !Kip.hasrepo("kip-test", "Missing.jl")
    @test Kip.findrepo("kip-test", "Bundled.jl") == joinpath(bundled, "kip-test", "Bundled.jl")
    @test Kip.findrepo("kip-test", "Both.jl") == joinpath(primary, "kip-test", "Both.jl")
    @test Kip.dir("github.com/kip-test/Bundled.jl") == realpath(joinpath(bundled, "kip-test", "Bundled.jl"))
    @test Kip.dir("github.com/kip-test/Both.jl") == realpath(joinpath(primary, "kip-test", "Both.jl"))
    @test Kip.getrepo("kip-test", "Bundled.jl") isa Kip.FrozenRepo
    @test Kip.require("github.com/kip-test/Bundled.jl").v == :bundled
    @test Kip.require("github.com/kip-test/Both.jl").v == :primary
    # Bundled repo was not copied or cloned into primary repos
    @test !ispath(joinpath(primary, "kip-test", "Bundled.jl"))
  finally
    empty!(Kip.checkouts)
    Core.eval(Kip, :(refs = $refs; repos = $repos; fallback_repos = $fallbacks))
    rm(dir, recursive=true, force=true)
  end
end

@testset "concurrent snapshot creation is atomic" begin
  kip_root = dirname(@__DIR__)
  julia = joinpath(Sys.BINDIR, Base.julia_exename())
  tmp = mktempdir()
  src_repo = joinpath(tmp, "repo")
  repo = repository(src_repo)
  for i in 1:20
    write(joinpath(src_repo, "part_$i.jl"), "const v$i = $i\n")
  end
  dest = joinpath(tmp, "refs", "snap")
  script = """
  pushfirst!(LOAD_PATH, $(repr(kip_root)))
  using Kip, LibGit2
  r = LibGit2.GitRepo($(repr(src_repo)))
  Kip.snapshot(r, $(repr(dest)))
  println("FILES:", count(f -> endswith(f, ".jl"), readdir($(repr(dest)))))
  """
  try
    procs = [run(pipeline(ignorestatus(`$julia --startup-file=no --project=$kip_root -e $script`), stdout=f, stderr=f); wait=false)
             for f in (joinpath(tmp, "s1.log"), joinpath(tmp, "s2.log"), joinpath(tmp, "s3.log"))]
    foreach(wait, procs)
    for (i, p) in enumerate(procs)
      out = read(joinpath(tmp, "s$i.log"), String)
      @test p.exitcode == 0
      @test occursin("FILES:21", out)
    end
    # No leftover .tmp.* directories in parent
    @test isempty(filter(startswith(".tmp."), readdir(dirname(dest))))
  finally
    rm(tmp, recursive=true, force=true)
  end
end
