# Releasing

Publishing a GitHub Release uploads the package to PyPI through
[`.github/workflows/publish.yml`](../.github/workflows/publish.yml).

## Versioning

The minor version follows dbt Core: `1.12.x` targets dbt Core 1.12. Features and
fixes for the same dbt Core version ship as patch releases.

## Steps

1. Open a pull request named `chore: bump version to X.Y.Z` that changes
   `dbt/adapters/risingwave/__version__.py`, and merge it after CI passes.
2. Create the release from the merged bump commit:

   ```sh
   gh release create vX.Y.Z --target <bump-commit-sha> --generate-notes
   ```

   Edit the generated notes to summarize user-facing changes and credit
   external contributors.
3. The `Publish to PyPI` workflow builds the sdist and wheel, then waits for
   approval on the `pypi` environment before it uploads.
4. Confirm the files at `https://pypi.org/project/dbt-risingwave/X.Y.Z/`.

If the workflow fails before the upload, fix the cause and re-run the failed
jobs.
