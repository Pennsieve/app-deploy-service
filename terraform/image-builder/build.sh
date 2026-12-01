#!/bin/sh
# App Store image build: BuildKit on CodeBuild (docs/builds.md).
#
# Builds a Dockerfile straight from git and pushes the image, the way the
# kaniko task does, with BuildKit (the engine behind `docker build`). The
# CodeBuild project runs this from its buildspec; it also runs as is in the
# rootful moby/buildkit image for local tests.
#
# Environment (set per build by the provisioner, StartBuild overrides):
#   CONTEXT          required; git context, e.g.
#                    https://github.com/org/repo.git#refs/tags/v1.2.3
#                    (git:// is rewritten to https://, as kaniko did)
#   DESTINATION      required; image to push, <registry>/<repo>:<tag>
#   BUILD_CACHE_REF  optional; this app's registry cache, <registry>/<repo>:<key>.
#                    Imported before and exported (mode=max) after the build.
#   BUILD_CACHE_IMPORT_REF
#                    optional; another cache to import (never exported): the
#                    app's default variant's, for a build of another variant
#   BUILD_ARGS       optional; Docker build args, one NAME=value per line
#                    (app.yml build.args, a variant's merged over the top level's)
#   BUILD_TARGET     optional; the Dockerfile stage to build (default: the last)
#   DOCKERFILE       optional; the Dockerfile's path in the repository
#                    (default: Dockerfile)
#   LAMBDA_STEP_RUNTIME_REGISTRY, LAMBDA_STEP_RUNTIME_VERSION
#                    optional; the Lambda step runtime's layer image is
#                    <registry>/pennsieve/lambda-step-runtime:<version> (the
#                    CodeBuild project reads the version from SSM per build).
#                    VERSION "latest" uses the newest vX.Y.Z tag in the
#                    repository at the time of the build (ecr:ListImages).
#                    Both set, the built stage gets the runtime binary and the
#                    label that marks it, <version> (below). Its registry is
#                    logged in to.
#   LAMBDA_STEP_RUNTIME_IMAGE
#                    optional; the layer image itself, instead of the two
#                    above (the label's value is then LAMBDA_STEP_RUNTIME_VERSION
#                    or the image's tag)
#   VARIANT          optional; the app variant this build makes, for the log
#   GIT_TOKEN        optional; token for a private GitHub repo
#   BUILD_PLATFORM   optional; default linux/amd64 (what the runners run)
#   DOCKERHUB_USERNAME, DOCKERHUB_PASSWORD
#                    optional; authenticated Docker Hub pulls
#   DOCKERHUB_MIRROR optional; registry mirror for docker.io, <registry>/<path>,
#                    e.g. the ECR pull-through cache <account>.dkr.ecr.<region>.amazonaws.com/docker-hub.
#                    buildkitd tries it first and falls back to Docker Hub.
#   BUILDKIT_HOST    optional; use this buildkitd instead of starting one
#   BUILDKITD_FLAGS  optional; extra flags for the buildkitd started here
#   DOCKER_CONFIG    optional; where registry credentials are written
#                    (default $HOME/.docker)
#
# ECR registries named by DESTINATION, BUILD_CACHE_REF or DOCKERHUB_MIRROR are logged in to
# with `aws ecr get-login-password` (the CodeBuild service role).
#
# Exit status is buildctl's: 0 = pushed, anything else = failed.
set -eu

log() { echo "build.sh: $*"; }
die() { echo "build.sh: error: $*" >&2; exit 2; }

[ -n "${CONTEXT:-}" ] || die "CONTEXT is required"
[ -n "${DESTINATION:-}" ] || die "DESTINATION is required"
platform=${BUILD_PLATFORM:-linux/amd64}

# GitHub turned off git://; kaniko silently cloned over https.
case "$CONTEXT" in
  git://*) CONTEXT="https://${CONTEXT#git://}" ;;
esac
# BuildKit clones an https context only when the URL ends in .git; otherwise
# it downloads the URL as a plain file (GitHub's HTML page).
url=${CONTEXT%%#*}
fragment=${CONTEXT#"$url"}
case "$url" in
  *.git) ;;
  *) url="${url%/}.git" ;;
esac
CONTEXT="$url$fragment"

if [ -z "${LAMBDA_STEP_RUNTIME_IMAGE:-}" ] && [ -n "${LAMBDA_STEP_RUNTIME_REGISTRY:-}" ] && [ -n "${LAMBDA_STEP_RUNTIME_VERSION:-}" ]; then
  # "latest": the newest release (vX.Y.Z, never an rc) in the runtime's
  # repository, looked up now, so a provisioner release reaches the next build
  # without a parameter change. Its registry is <account>.dkr.ecr.<region>...
  if [ "$LAMBDA_STEP_RUNTIME_VERSION" = latest ]; then
    runtime_account=$(echo "$LAMBDA_STEP_RUNTIME_REGISTRY" | cut -d. -f1)
    runtime_region=$(echo "$LAMBDA_STEP_RUNTIME_REGISTRY" | cut -d. -f4)
    runtime_tags=$(aws ecr list-images --region "$runtime_region" --registry-id "$runtime_account" \
      --repository-name pennsieve/lambda-step-runtime --filter tagStatus=TAGGED \
      --query 'imageIds[].imageTag' --output text) ||
      die "listing the Lambda step runtime's releases in $LAMBDA_STEP_RUNTIME_REGISTRY failed"
    LAMBDA_STEP_RUNTIME_VERSION=$(printf '%s\n' $runtime_tags | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n 1 || true)
    [ -n "$LAMBDA_STEP_RUNTIME_VERSION" ] || die "no Lambda step runtime release in $LAMBDA_STEP_RUNTIME_REGISTRY"
    log "Lambda step runtime: latest release is $LAMBDA_STEP_RUNTIME_VERSION"
  fi
  LAMBDA_STEP_RUNTIME_IMAGE="$LAMBDA_STEP_RUNTIME_REGISTRY/pennsieve/lambda-step-runtime:$LAMBDA_STEP_RUNTIME_VERSION"
fi

# --- registry credentials and buildkitd (buildkitd.sh) --------------------
# shellcheck source=buildkitd.sh
. "${BUILDKIT_LIB:-$(dirname "$0")/buildkitd.sh}"
registry_login "$DESTINATION" "${BUILD_CACHE_REF:-}" "${BUILD_CACHE_IMPORT_REF:-}" "${DOCKERHUB_MIRROR:-}" "${LAMBDA_STEP_RUNTIME_IMAGE:-}"
start_buildkitd

# --- the Lambda step runtime ----------------------------------------------
# Every App Store image carries the Lambda step runtime
# (compute-node-aws-provisioner-v2, cmd/lambda-step-runtime) at
# /opt/pennsieve/lambda-step-runtime and a label naming its version: a
# compute node runs the image on Lambda by making the runtime the function's
# entrypoint, and the runtime runs the image's own entrypoint and command.
# The two lines go into the Dockerfile, at the end of the stage the build
# makes, so the image pushed is the final one: one push, one SOCI index, one
# digest. The Dockerfile is read from a shallow clone of the context; the
# build context itself is still the git URL.
#
# An image whose entrypoint is Lambda's own (the AWS Lambda base images'
# /lambda-entrypoint.sh, or awslambdaric) is refused: under the runtime it
# would start the Runtime Interface Emulator and wait forever.
dockerfile_dir=""
if [ -n "${LAMBDA_STEP_RUNTIME_IMAGE:-}" ]; then
  runtime_version=${LAMBDA_STEP_RUNTIME_VERSION:-${LAMBDA_STEP_RUNTIME_IMAGE##*:}}
  src=/tmp/build-src
  rm -rf "$src"
  ref=${fragment#\#}
  log "reading ${DOCKERFILE:-Dockerfile} from $url${ref:+ at $ref}"
  (
    export GIT_TERMINAL_PROMPT=0
    if [ -n "${GIT_TOKEN:-}" ]; then
      # the token goes to git through askpass, never into a command line
      askpass=/tmp/git-askpass.sh
      (umask 077 && printf '#!/bin/sh\ncase "$1" in *sername*) echo x-access-token ;; *) echo "$GIT_TOKEN" ;; esac\n' > "$askpass")
      chmod 700 "$askpass"
      export GIT_ASKPASS="$askpass"
    fi
    git init -q "$src"
    git -C "$src" remote add origin "$url"
    git -C "$src" fetch -q --depth 1 origin "${ref:-HEAD}"
    git -C "$src" checkout -q FETCH_HEAD
  ) || die "could not read the Dockerfile from $url"
  dockerfile="$src/${DOCKERFILE:-Dockerfile}"
  [ -f "$dockerfile" ] || die "${DOCKERFILE:-Dockerfile} is not in the repository"

  dockerfile_dir=/tmp/build-dockerfile
  rm -rf "$dockerfile_dir"
  mkdir -p "$dockerfile_dir"
  awk -v target="${BUILD_TARGET:-}" -v image="$LAMBDA_STEP_RUNTIME_IMAGE" -v version="$runtime_version" '
    function lower(s) { return tolower(s) }
    function add() {
      print ""
      print "# Added by the Pennsieve App Store build: the Lambda step runtime (app-deploy-service, docs/builds.md)"
      print "COPY --from=" image " /opt/pennsieve/lambda-step-runtime /opt/pennsieve/lambda-step-runtime"
      print "LABEL net.pennsieve.lambda-step-runtime=" version
      added = 1
    }
    # a FROM line starts a stage; the lines go at the end of the target stage
    # (the last one when no target is named): before the next stage, or at EOF
    lower($1) == "from" {
      if (in_target) { add(); in_target = 0 }
      n++
      name = ""
      for (i = 2; i < NF; i++) if (lower($i) == "as") name = $(i + 1)
      base = $2
      if (lower(base) ~ /^(public\.ecr\.aws\/lambda\/|amazon\/aws-lambda-)/) lambda_base[n] = 1
      stage_base[n] = base; stage_name[n] = name
      # a named target gets the lines before the stage after it; with no
      # target they go at the end of the last stage, at EOF
      if (target == "") target_n = n
      else if (lower(target) == lower(name) || target == n - 1) { in_target = 1; target_n = n }
      else in_target = 0
      entrypoint_set[n] = 0
    }
    lower($1) == "entrypoint" || lower($1) == "cmd" {
      if (lower($0) ~ /awslambdaric|lambda-entrypoint/) refused = "its " $1 " runs " ($0 ~ /awslambdaric/ ? "awslambdaric" : "lambda-entrypoint.sh")
      if (lower($1) == "entrypoint") entrypoint_set[n] = 1
    }
    { print }
    END {
      if (!target_n) { print "build.sh: error: the Dockerfile has no stage " target > "/dev/stderr"; exit 3 }
      if (!added && target_n == n) add()
      # the target stage, or a stage it builds on, is a Lambda base image and
      # nothing replaced the base entrypoint
      s = target_n; ep = entrypoint_set[s]
      while (!ep && s && (s in stage_base)) {
        if (s in lambda_base) { refused = "it is built from the AWS Lambda base image " stage_base[s] " and sets no ENTRYPOINT of its own"; break }
        next_s = 0
        for (j = 1; j < s; j++) if (lower(stage_name[j]) == lower(stage_base[s])) next_s = j
        s = next_s; if (s) ep = entrypoint_set[s]
      }
      if (refused != "") { print "build.sh: error: this image cannot run on Lambda through the Lambda step runtime: " refused ". Use a plain base image and a normal entrypoint; the runtime runs it on Lambda without any Lambda-specific code." > "/dev/stderr"; exit 4 }
      if (!added) { print "build.sh: error: the runtime lines were not added" > "/dev/stderr"; exit 3 }
    }
  ' "$dockerfile" > "$dockerfile_dir/Dockerfile" || die "preparing the Dockerfile failed"
  log "added the Lambda step runtime $runtime_version ($LAMBDA_STEP_RUNTIME_IMAGE) to the built stage"
fi

# --- build ----------------------------------------------------------------
# No attestations: the pushed tag must stay one image manifest (not an index
# with an attestation manifest), the shape the SOCI index builder and
# image_resolver expect. buildctl adds none unless asked, and ANY
# --opt attest:provenance=... value asks, even "false" or "disabled=true"
# (both checked with v0.34.1: they push an index with an attestation
# manifest). So provenance stays off by never passing attest:*.
# Layers are gzip, which SOCI can index.
set -- build \
  --frontend dockerfile.v0 \
  --opt "context=$CONTEXT" \
  --opt "platform=$platform" \
  --output "type=image,name=$DESTINATION,push=true,compression=gzip" \
  --metadata-file /tmp/build-metadata.json \
  --progress plain

if [ -n "${GIT_TOKEN:-}" ]; then
  # The git source authenticates github.com with this secret.
  set -- "$@" --secret id=GIT_AUTH_TOKEN,env=GIT_TOKEN
fi

# app.yml's build settings (dockerfile.v0 frontend options).
if [ -n "${BUILD_ARGS:-}" ]; then
  # one NAME=value per line; names were checked by the provisioner, and a
  # value may hold spaces, "=" or quotes (each is one argv entry)
  while IFS= read -r arg; do
    [ -n "$arg" ] || continue
    case "$arg" in
      [A-Za-z_]*=*) ;;
      *) die "BUILD_ARGS line is not NAME=value: $arg" ;;
    esac
    set -- "$@" --opt "build-arg:$arg"
    log "build arg ${arg%%=*}"
  done <<EOF
$BUILD_ARGS
EOF
fi
if [ -n "${BUILD_TARGET:-}" ]; then
  set -- "$@" --opt "target=$BUILD_TARGET"
fi
if [ -n "$dockerfile_dir" ]; then
  # the Dockerfile with the runtime added; the context stays the git URL.
  # Naming the Dockerfile's local explicitly (dockerfilekey) is what makes
  # the frontend read it there rather than from the remote context.
  set -- "$@" --local "dockerfile=$dockerfile_dir" --opt dockerfilekey=dockerfile --opt "filename=Dockerfile"
elif [ -n "${DOCKERFILE:-}" ]; then
  # read from the git context, like the default Dockerfile
  set -- "$@" --opt "filename=$DOCKERFILE"
fi

if [ -n "${BUILD_CACHE_REF:-}" ]; then
  # One cache per app (per variant: a variant other than the default has
  # its own, so concurrent builds of one release never export to the same
  # ref); a failed export never fails the build.
  set -- "$@" --import-cache "type=registry,ref=$BUILD_CACHE_REF"
  if [ -n "${BUILD_CACHE_IMPORT_REF:-}" ] && [ "$BUILD_CACHE_IMPORT_REF" != "$BUILD_CACHE_REF" ]; then
    # layers shared with the default variant (base image, dependencies)
    set -- "$@" --import-cache "type=registry,ref=$BUILD_CACHE_IMPORT_REF"
  fi
  set -- "$@" \
    --export-cache "type=registry,ref=$BUILD_CACHE_REF,mode=max,image-manifest=true,oci-mediatypes=true,ignore-error=true"
fi

log "building $CONTEXT${VARIANT:+ (variant $VARIANT)}${BUILD_TARGET:+ target $BUILD_TARGET}${DOCKERFILE:+ from $DOCKERFILE} for $platform -> $DESTINATION"
start=$(date +%s)
buildctl "$@"
end=$(date +%s)

digest=$(sed -n 's/.*"containerimage.digest": *"\([^"]*\)".*/\1/p' /tmp/build-metadata.json | head -1)
media_type=$(tr -d '\n' </tmp/build-metadata.json | sed -n 's/.*"containerimage.descriptor": *{[^}]*"mediaType": *"\([^"]*\)".*/\1/p')
# Same shape as kaniko's last line ("Pushed <repo>@sha256:..."), for log searches.
echo "Pushed ${DESTINATION%:*}@${digest} (${media_type:-unknown media type}) in $((end - start))s"

case "$media_type" in
  *index*|*manifest.list*)
    # Should not happen (see above). Fail loudly rather than mark a version
    # deployed whose tag the SOCI index builder cannot index.
    die "pushed an image index ($media_type), expected a single image manifest"
    ;;
esac
