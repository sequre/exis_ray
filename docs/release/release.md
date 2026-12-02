# Release — exis_ray

> meta: artefacto release · RFC-014 · escrito a mano por el agente en el release 1.0.0 (2026-12-02), leyendo `.github/workflows/release.yml`, `.github/workflows/main.yml`, `exis_ray.gemspec`, `lib/exis_ray/version.rb` y `CHANGELOG.md` — **no** lo generó `arch-structure` · sin verificación humana todavía · cobertura: §a estructura completa; §b deploy/rollback/ambientes según el régimen de gema (igual que `bug_bunny` y `docker-swarm`)

## 1. Resumen

Gema Ruby publicada en RubyGems. Release por **tag `v*`**: el push del tag dispara el workflow `Publish to RubyGems`, que hace `gem build` + `gem push`. Una gema no despliega: publica. No hay `Dockerfile`, branches de ambiente ni staging.

## 2. Cuerpo

### §a Estructura (verificable del código)

| campo | valor | fuente |
|---|---|---|
| versión actual | `1.0.0` | `lib/exis_ray/version.rb` (`ExisRay::VERSION`) ← `exis_ray.gemspec` (`spec.version`) |
| esquema de versión | SemVer (`MAJOR.MINOR.PATCH`); desde 1.0 un minor no rompe | `CHANGELOG.md` |
| artefacto liberado | gema `exis_ray` a RubyGems | `exis_ray.gemspec` (`spec.name`), `.github/workflows/release.yml` |
| changelog | `CHANGELOG.md`, una entrada fechada por versión | `CHANGELOG.md` |
| licencia | MIT | `exis_ray.gemspec` (`spec.license`) |
| build-trigger | push de tag `v*` | `.github/workflows/release.yml` (`on.push.tags: ['v*']`) |
| patrón de trigger (RFC-014) | patrón 1 — publish per-repo-visible (tag → RubyGems) | `.github/workflows/release.yml` |
| runner de release | `ubuntu-latest`, Ruby `3.2` | `.github/workflows/release.yml` |
| pasos de publish | `gem build *.gemspec` + `gem push *.gem` | `.github/workflows/release.yml` |
| credencial de publish | `secrets.RUBYGEMS_API_KEY` | `.github/workflows/release.yml` |
| Ruby mínimo | `>= 2.6.0` | `exis_ray.gemspec` (`required_ruby_version`) |
| contenido empaquetado | todo lo trackeado por git salvo `bin/`, `Gemfile*`, `.gitignore`, `.github/`, `.rubocop.yml` y el gemspec: incluye `lib`, `skill` y `docs` (version-locked, RFC-008) | `exis_ray.gemspec` (`spec.files`) |
| CI (no gatea el release) | workflow `Ruby` (`main.yml`), Ruby `3.4.4`, `bundle exec rake`. Corre en `pull_request` y en push a **`master`** — la rama por defecto es `main`, así que **no corre en push a `main`** | `.github/workflows/main.yml` |
| dependencias runtime | `activesupport >= 6.0`, `railties >= 6.0` | `exis_ray.gemspec` |

### §b Deploy · rollback · ambientes

| dimensión | valor |
|---|---|
| deploy | disponibilidad en RubyGems tras el `gem push`; cada servicio la toma al subir su `Gemfile` |
| rollback | un patch nuevo con el arreglo. RubyGems no deja re-publicar el mismo número; `gem yank` sólo en casos graves (rompe a quien fijó esa versión) |
| ambientes | no aplica: un solo artefacto |
| dueño del release | Gabriel (mantenedor) |

## 3. Inferencias

| afirmación | confidence | a verificar |
|---|---|---|
| El tag publica aunque el CI no haya corrido | declared | `release.yml` no depende de `main.yml`; el gate es local (la skill `gem-release`) |
| El CI no corre en push a `main` | declared | `main.yml` escucha `branches: [master]`; la rama por defecto del repo es `main` |

## 4. Cobertura y fronteras

- El paso a paso del release lo ejecuta la skill `gem-release`; esto documenta el contrato.
- La configuración runtime vive en `docs/config/configuracion.md`; la suite, en `docs/test/testing.md`.
