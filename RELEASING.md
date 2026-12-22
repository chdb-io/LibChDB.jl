# Releasing LibChDB.jl

LibChDB.jl is released through Julia's [General registry](https://github.com/JuliaRegistries/General).
It is not registered yet.

## A release

1. If the engine changes, regenerate `Artifacts.toml` for the chdb-core release the package was
   tested with:

   ```sh
   julia scripts/update_artifacts.jl X.Y.Z
   ```

   Use a stable release only. Once a LibChDB version is registered, the Julia package servers mirror its
   artifacts, so the tarballs it points at must never change or disappear. Release candidate and nightly
   assets do not meet that bar. Pkg keeps the file modes of the tarballs, and Windows only loads a
   `libchdb.dll` that is executable, which the script checks.
2. Bump `version` in `Project.toml`. A registered version may only step by 0.0.1, 0.1.0 or 1.0.0 from
   the last one.
3. Merge to `main` with CI green, and comment on the merge commit:

   ```
   @JuliaRegistrator register
   ```

   Breaking versions (for example 0.1 → 0.2) need a `Release notes:` section in that comment. The
   [JuliaRegistrator app](https://github.com/apps/juliateam-registrator) must be installed on the
   repository for the comment to work.
4. Once the registry merges the pull request Registrator opens, TagBot (`.github/workflows/TagBot.yml`)
   tags the commit and creates the GitHub release.

## The name

General's [naming guidelines](https://github.com/JuliaRegistries/General/blob/master/NAMING_GUIDELINES.md)
ask a package that wraps an external library to say so in its name (rule 6, since February 2026), and
names of at least 5 characters (rule 4). `LibChDB` does both and passes AutoMerge's checks, where
`ChDB` would not. AutoMerge also requires the repository URL to end in `/LibChDB.jl.git`. A new
package waits 3 days before AutoMerge merges its first registration.

## Compat bumps

CompatHelper (`.github/workflows/CompatHelper.yml`) opens a pull request each week when a dependency
has a release outside the `[compat]` bounds. For that, enable "Allow GitHub Actions to create and
approve pull requests" in the repository's Actions settings.
