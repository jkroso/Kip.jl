using Test, LibGit2
pushfirst!(LOAD_PATH, joinpath(@__DIR__, ".."))
using Kip

sig() = LibGit2.Signature("Kip", "kip@example.com", round(Int, time()), 0)

function init_repo_on_branch(dir, branch; files=Dict("main.jl" => "x = 1\n"))
  mkpath(dir)
  repo = LibGit2.init(dir)
  # Point HEAD at the requested branch before the initial commit
  write(joinpath(dir, ".git", "HEAD"), "ref: refs/heads/$branch\n")
  for (rel, content) in files
    p = joinpath(dir, rel)
    mkpath(dirname(p))
    write(p, content)
    LibGit2.add!(repo, rel)
  end
  LibGit2.commit(repo, "initial"; author=sig(), committer=sig())
  repo
end

@testset "pkg installation and classification" begin
  @testset "PKG_LOCK" begin
    @test Kip.PKG_LOCK isa ReentrantLock
  end

  @testset "is_pkg3_pkg" begin
    tmp = mktempdir()
    try
      # No project file -> false
      empty_dir = joinpath(tmp, "empty")
      mkpath(empty_dir)
      @test !Kip.is_pkg3_pkg(empty_dir)

      # REQUIRE -> true
      req_dir = joinpath(tmp, "legacy")
      mkpath(req_dir)
      write(joinpath(req_dir, "REQUIRE"), "julia 0.7\n")
      @test Kip.is_pkg3_pkg(req_dir)

      # Environment Project.toml (no name) -> false
      env_dir = joinpath(tmp, "env_only")
      mkpath(env_dir)
      write(joinpath(env_dir, "Project.toml"), """
        [deps]
        JSON3 = "0f8b85d8-7281-11e9-16c2-39a750bddbf1"
        [compat]
        JSON3 = "1"
        """)
      @test !Kip.is_pkg3_pkg(env_dir)

      # Empty or non-string name -> false
      empty_name_dir = joinpath(tmp, "empty_name")
      mkpath(empty_name_dir)
      write(joinpath(empty_name_dir, "Project.toml"), "name = \"\"\n")
      @test !Kip.is_pkg3_pkg(empty_name_dir)

      nonstr_name_dir = joinpath(tmp, "nonstr_name")
      mkpath(nonstr_name_dir)
      write(joinpath(nonstr_name_dir, "Project.toml"), "name = 123\n")
      @test !Kip.is_pkg3_pkg(nonstr_name_dir)

      # Real Pkg3 package (Project.toml with name) -> true
      pkg_dir = joinpath(tmp, "Foo.jl")
      mkpath(pkg_dir)
      write(joinpath(pkg_dir, "Project.toml"), """
        name = "Foo"
        uuid = "11111111-2222-3333-4444-555555555555"
        """)
      @test Kip.is_pkg3_pkg(pkg_dir)

      # JuliaProject.toml with name -> true; without name -> false
      jp_named = joinpath(tmp, "Bar.jl")
      mkpath(jp_named)
      write(joinpath(jp_named, "JuliaProject.toml"), "name = \"Bar\"\n")
      @test Kip.is_pkg3_pkg(jp_named)

      jp_env = joinpath(tmp, "bar_env")
      mkpath(jp_env)
      write(joinpath(jp_env, "JuliaProject.toml"), "[deps]\n")
      @test !Kip.is_pkg3_pkg(jp_env)

      # .lad repo with main.jl and Project.toml (even with name) -> false
      lad_dir = joinpath(tmp, "demo.lad")
      mkpath(lad_dir)
      write(joinpath(lad_dir, "main.jl"), "x = 1\n")
      write(joinpath(lad_dir, "Project.toml"), "name = \"Demo\"\n")
      @test !Kip.is_pkg3_pkg(lad_dir)
      @test !Kip.is_pkg3_pkg(lad_dir * "/")

      # .lad repo with Project.toml (no name) and main.jl -> false
      lad_env = joinpath(tmp, "demo_env.lad")
      mkpath(lad_env)
      write(joinpath(lad_env, "main.jl"), "x = 1\n")
      write(joinpath(lad_env, "Project.toml"), "[deps]\n")
      @test !Kip.is_pkg3_pkg(lad_env)

      # .lad repo with named Project.toml and NO main.jl -> true
      lad_pkg = joinpath(tmp, "nomain.lad")
      mkpath(lad_pkg)
      write(joinpath(lad_pkg, "Project.toml"), "name = \"NoMain\"\n")
      @test Kip.is_pkg3_pkg(lad_pkg)

      # Malformed Project.toml -> conservative true
      bad_dir = joinpath(tmp, "bad_toml")
      mkpath(bad_dir)
      write(joinpath(bad_dir, "Project.toml"), "name = [unclosed\n")
      @test Kip.is_pkg3_pkg(bad_dir)
    finally
      rm(tmp; recursive=true, force=true)
    end
  end

  @testset "default_branch" begin
    tmp = mktempdir()
    try
      r_main = init_repo_on_branch(joinpath(tmp, "on_main"), "main")
      @test Kip.default_branch(r_main) == "main"
      close(r_main)

      r_master = init_repo_on_branch(joinpath(tmp, "on_master"), "master")
      @test Kip.default_branch(r_master) == "master"
      # Detach HEAD -> nothing
      oid = string(LibGit2.head_oid(r_master))
      LibGit2.checkout!(r_master, oid)
      @test Kip.default_branch(r_master) === nothing
      close(r_master)

      # Orphan repo (no commits) -> nothing
      orphan_dir = joinpath(tmp, "orphan")
      r_orphan = LibGit2.init(orphan_dir)
      @test Kip.default_branch(r_orphan) === nothing
      close(r_orphan)

      # FrozenRepo -> nothing
      @test Kip.default_branch(Kip.FrozenRepo(tmp)) === nothing
    finally
      rm(tmp; recursive=true, force=true)
    end
  end

  @testset "@use macro expands to ensure_load_path! and install_pkg! inside !generating_output()" begin
    ex = macroexpand(Main, :(@use UninstalledDemoPkg))
    s = string(ex)
    @test occursin("ensure_load_path!", s)
    @test occursin("install_pkg!", s)
    @test occursin("UninstalledDemoPkg", s)
    @test !occursin("ACTIVE_PROJECT", s)
    @test !occursin("pushfirst!", s)
    # ensure_load_path! and install_pkg! must both be guarded by !Base.generating_output()
    stmts = filter(x -> !(x isa LineNumberNode), ex.args)
    @test length(stmts) == 2
    @test Meta.isexpr(stmts[1], :if)
    @test occursin("generating_output", string(stmts[1].args[1]))
    @test occursin("ensure_load_path!", string(stmts[1].args[2]))
    @test occursin("install_pkg!", string(stmts[1].args[2]))
    @test Meta.isexpr(stmts[2], :import)
    # Already-identifiable package is a no-op
    @test Kip.install_pkg!("Dates") === nothing
  end

  @testset "require_package installs into Kip.initial_pwd, not base" begin
    tmp = mktempdir()
    old_initial_pwd = Kip.initial_pwd
    old_active = Base.ACTIVE_PROJECT[]
    old_load_path = copy(LOAD_PATH)
    old_depot_path = copy(DEPOT_PATH)
    try
      pkg_uuid = "a1b2c3d4-e5f6-4789-abcd-ef0123456789"
      origin_dir = joinpath(tmp, "origin", "TinyMainPkg.jl")
      r_origin = init_repo_on_branch(origin_dir, "main"; files=Dict(
        "Project.toml" => """
          name = "TinyMainPkg"
          uuid = "$pkg_uuid"
          version = "0.1.0"
          """,
        "src/TinyMainPkg.jl" => """
          module TinyMainPkg
          const answer = 42
          end
          """,
      ))
      close(r_origin)

      clone_dir = joinpath(tmp, "clone", "TinyMainPkg.jl")
      mkpath(dirname(clone_dir))
      repo = LibGit2.clone(origin_dir, clone_dir)

      user_env = joinpath(tmp, "user_env")
      base_dir = joinpath(tmp, "ext_base")
      temp_depot = joinpath(tmp, "depot")
      mkpath(user_env)
      mkpath(base_dir)
      mkpath(temp_depot)

      pushfirst!(DEPOT_PATH, temp_depot)
      Core.eval(Kip, :(initial_pwd = $user_env))

      mod = try
        Kip.require_package(repo, base_dir, "TinyMainPkg", nothing)
      finally
        close(repo)
      end

      @test mod isa Module
      @test mod.answer == 42
      # Installed in user_env (Kip.initial_pwd), NOT in base_dir
      @test isfile(joinpath(user_env, "Project.toml"))
      @test haskey(Kip.TOML.parsefile(joinpath(user_env, "Project.toml"))["deps"], "TinyMainPkg")
      @test !isfile(joinpath(base_dir, "Project.toml"))
      # Active project was restored
      @test Base.ACTIVE_PROJECT[] == old_active

      # Second require_package on a no-remote local repo exercises update_pkg without crashing
      r_noremote = LibGit2.GitRepo(origin_dir)
      mod_noremote = try
        Kip.require_package(r_noremote, base_dir, "TinyMainPkg", nothing)
      finally
        close(r_noremote)
      end
      @test mod_noremote === mod

      # update_pkg with G === nothing returns cleanly without error
      r_clone = LibGit2.GitRepo(clone_dir)
      try
        @test Kip.update_pkg(r_clone, nothing, nothing) === nothing
      finally
        close(r_clone)
      end

      # require_package succeeds on both install and already-installed paths when Git is not on LOAD_PATH
      nogit_uuid = "b2c3d4e5-f6a7-4890-bcde-f01234567890"
      nogit_origin = joinpath(tmp, "origin", "TinyNoGitPkg.jl")
      r_nogit_origin = init_repo_on_branch(nogit_origin, "main"; files=Dict(
        "Project.toml" => """
          name = "TinyNoGitPkg"
          uuid = "$nogit_uuid"
          version = "0.1.0"
          """,
        "src/TinyNoGitPkg.jl" => """
          module TinyNoGitPkg
          const val = 99
          end
          """,
      ))
      close(r_nogit_origin)
      nogit_clone = joinpath(tmp, "clone", "TinyNoGitPkg.jl")
      r_nogit = LibGit2.clone(nogit_origin, nogit_clone)
      saved_lp = copy(LOAD_PATH)
      try
        empty!(LOAD_PATH)
        push!(LOAD_PATH, user_env, "@stdlib")
        @test Base.locate_package(Kip.git_id) === nothing
        mod_ng1 = Kip.require_package(r_nogit, base_dir, "TinyNoGitPkg", nothing)
        @test mod_ng1 isa Module
        @test mod_ng1.val == 99
        # Second call hits the is_installed -> update_pkg(..., nothing) path without Git
        mod_ng2 = Kip.require_package(r_nogit, base_dir, "TinyNoGitPkg", nothing)
        @test mod_ng2 === mod_ng1
      finally
        close(r_nogit)
        empty!(LOAD_PATH); append!(LOAD_PATH, saved_lp)
      end

      # FrozenRepo finds already-installed package via initial_pwd and restores LOAD_PATH
      filter!(!=(user_env), LOAD_PATH)
      @test !(user_env in LOAD_PATH)
      frozen = Kip.FrozenRepo(clone_dir)
      mod2 = Kip.require_package(frozen, base_dir, "TinyMainPkg", nothing)
      @test mod2 === mod
      @test user_env in LOAD_PATH

      # FrozenRepo finds already-identifiable package on LOAD_PATH even if absent from base and initial_pwd
      empty_env = joinpath(tmp, "empty_env")
      mkpath(empty_env)
      Core.eval(Kip, :(initial_pwd = $empty_env))
      @test Kip.require_package(frozen, base_dir, "Dates", nothing) === Base.require(Base.identify_package("Dates"))

      # FrozenRepo errors clearly when package is missing
      @test_throws ErrorException Kip.require_package(frozen, base_dir, "DefinitelyMissingPkg", nothing)
    finally
      Core.eval(Kip, :(initial_pwd = $old_initial_pwd))
      Base.ACTIVE_PROJECT[] = old_active
      empty!(LOAD_PATH); append!(LOAD_PATH, old_load_path)
      empty!(DEPOT_PATH); append!(DEPOT_PATH, old_depot_path)
      rm(tmp; recursive=true, force=true)
    end
  end
end
