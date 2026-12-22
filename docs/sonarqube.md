# SonarQube

This page covers how the action resolves the `sonarqube` settings of each package and runs the SonarQube scan. See the [README](../README.md#sonarqube-1) for the fields of `platform-config.sonarqube`.

## How settings are resolved

Each setting of a package is resolved field by field: its `packages` item, then the platform level, then the package's `Scan.toml` and properties file. Paths in `platform-config` are relative to the repository root. Paths in `Scan.toml` are relative to the folder of `Scan.toml`, or to the package for a remote one, as `bal scan` resolves them.

- **Platform plugin:** `plugin-path` or `plugin-version`, otherwise the `path` of the `sonarqube` `[[platform]]` entry in `Scan.toml` (a relative path or an `https` URL), otherwise version `1.0.0-beta.1`. An absolute path fails, since it points to one machine. A `plugin-path` or `plugin-version` in an item replaces both platform-level fields.
- **Properties file:** `properties-file`, otherwise `sonarProjectPropertiesPath` in `Scan.toml`, otherwise `sonar-project.properties` in the package root, if it exists. Like `bal scan`, a relative `sonarProjectPropertiesPath` is looked up next to `Scan.toml` first, then in the package, so a `Scan.toml` shared through `configPath` can name each package's own properties file.
- **Server and token:** an item that sets `host-url` must also set `token`, so a token is never sent to a server it was not configured for. For the same reason, a package that takes its server URL from `sonar.host.url` in its properties file must set its own `token` under `packages`: the platform-level token goes only to a `host-url` in `platform-config`. Every URL must be `https`, including one from the properties file.
- **Project:** each package is a separate SonarQube analysis, so packages on the same server need different project keys. `project-key` and `project-name` at the platform level are for a scan of one package, counted after `exclude-paths`: with more packages they fail, so set them for each package under `packages`. With one package, setting the same field at the platform level and in its item also fails.

The action passes the settings to SonarScanner through the `SONAR_HOST_URL`, `SONAR_TOKEN` and `SONAR_SCANNER_JSON_PARAMS` environment variables of each package's `bal scan` process, never on the command line. SonarScanner gives them precedence over the properties file, and keeps the file's other settings.

## Platform plugin

The platform plugin is published to GitHub Packages, which needs a token with `read:packages` even for public packages. Give the job `packages: read`, or set `plugin-path` to a JAR in the repository or an `https` URL.

## Workspaces

A workspace reports to SonarQube as one project. `bal scan` scans every member, then runs SonarScanner once from the workspace root, with the findings of every member, and reports only to the `[[platform]]` entries of the workspace's `Scan.toml`. A `sonarqube` entry in a member's own `Scan.toml` is ignored, and `bal scan` warns about it.

The workspace's settings are resolved as a package's are, from the workspace root: its `packages` item has the workspace's path, and its `Scan.toml` and `sonar-project.properties` are those in the workspace root, or the `Scan.toml` that `[scan] configPath` in the workspace's `Ballerina.toml` names. For the SonarQube scan, the action points the `sonarqube` entry of the workspace's `Scan.toml` to the platform plugin, or creates the file when the workspace has none, and then restores it.

When `paths` has both a workspace and one of its members, or a directory inside a member, only the workspace is scanned, with a notice, and it reports with the platforms of its own `Scan.toml`. A `packages` item has the workspace's path: an item with the path of one of its members fails the step.

`bal scan` cannot leave a member out of a workspace scan. A member that `exclude-paths` matches is still built and scanned, so its errors still fail the scan, and the action warns about it. Its findings are left out of the SARIF file and the gate, and, with platform plugin `1.0.0` or later, its files are left out of the SonarQube project, as in [Excluded files](#excluded-files). A workspace whose members are all excluded is not scanned, with a notice. `packages-scanned` counts every member that is scanned, excluded or not.

To report each member to a project of its own instead, or to leave a member out of the scan, list the member package directories in `paths`, rather than the workspace or a directory above it, and give each its own project key. `bal scan` then scans each member as a package, with its own `Scan.toml`. For a member without a `Scan.toml` of its own, the `Scan.toml` the SonarQube scan writes starts from a copy of the workspace's, without its `sonarqube` entry, so its `[rule]`, `[analysis]` and `[suppression]` settings still apply.

## Forks and Dependabot

Runs for pull requests from forks, such as `pull_request` and `pull_request_review` runs, get no secrets. Runs triggered by Dependabot on any event other than `pull_request_target` and `workflow_run` get only Dependabot secrets, not Actions secrets, so store the SonarQube token as a Dependabot secret too to analyze them.

`pull_request_target` runs, including those for forks and Dependabot, get the base repository's secrets and a `GITHUB_TOKEN` that can write. Do not check out, scan or run the pull request's code in such a run: building it, or loading a platform plugin or `Scan.toml` it changes, can run that code with the SonarQube token and the write token. Scan pull requests from `pull_request` runs instead.

Fork runs get a read-only `GITHUB_TOKEN`. Dependabot runs get a read-only `GITHUB_TOKEN` by default, and a workflow can grant `security-events: write` through the `permissions` key. In such a run, the action skips SonarQube with a warning when a token is empty, and still produces the SARIF file.

The action still tries the upload to code scanning, which accepts uploads with a read-only token from `pull_request` runs, and from other runs whose token can write security events. When the upload fails in such a run on an event other than `pull_request`, the action reports it as skipped with a warning instead of failing. In a `pull_request` run, a failed upload fails the step, since it is not caused by the read-only token. Save the SARIF file with `artifacts: true` and upload it from a trusted `workflow_run` workflow.

## Excluded files

With `exclude-tests: true`, `bal scan` leaves the test sources out, so SonarQube receives no findings in them either. A package that `exclude-paths` excludes is not scanned at all, so it reaches neither the SARIF file nor SonarQube. A member of a scanned workspace is the exception: it is still scanned, as [Workspaces](#workspaces) describes.

With platform plugin `1.0.0` or later, files that `exclude-paths` excludes within a scanned package or workspace are left out of SonarQube too. The action converts the globs to patterns relative to the package or workspace root, or to `sonar.projectBaseDir` when it is set, and passes them to SonarScanner as `sonar.exclusions` and `sonar.test.exclusions`. They are added to those you set in the properties file or `SONAR_SCANNER_JSON_PARAMS`, and the platform plugin adds its own, which leave out non-Ballerina files and the test directories. SonarQube then leaves these files out of the project, and closes the issues it had in them. With a `sonar.projectBaseDir` outside the repository, the action warns and passes no patterns, so set `sonar.exclusions` yourself.

The default plugin, `1.0.0-beta.1`, replaces both properties with its own, so SonarQube still receives the findings in those files, with a warning from the action. The action also warns for a plugin given as a file or URL, whose version it does not know. With such a plugin, ignore them with `sonar.issue.ignore.multicriteria` in the properties file, or with **Ignore Issues on Multiple Criteria** in the project's analysis scope settings in SonarQube.

## Cache

SonarScanner downloads its scanner engine and every analyzer the server has installed, including the Ballerina language plugin. The action keeps them, and the SonarScanner CLI, in the GitHub Actions cache, so later jobs and runs restore them instead of downloading them again. See [How it works](how-it-works.md#sonarscanner-cache).
