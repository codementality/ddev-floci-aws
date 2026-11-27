#!/usr/bin/env bats

# Bats is a testing framework for Bash
# Documentation https://bats-core.readthedocs.io/en/stable/
#
# For local tests, install bats-core, bats-assert, bats-file, bats-support
# And run this in the add-on root directory:
#   bats ./tests/test.bats
# To exclude release tests:
#   bats ./tests/test.bats --filter-tags '!release'

setup() {
  set -eu -o pipefail

  # Override this variable for your add-on:
  export GITHUB_REPO=codementality/ddev-floci-aws

  TEST_BREW_PREFIX="$(brew --prefix 2>/dev/null || true)"
  export BATS_LIB_PATH="${BATS_LIB_PATH}:${TEST_BREW_PREFIX}/lib:/usr/lib/bats"
  bats_load_library bats-assert
  bats_load_library bats-file
  bats_load_library bats-support

  export DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")/.." >/dev/null 2>&1 && pwd)"
  export PROJNAME="test-$(basename "${GITHUB_REPO}")"
  mkdir -p "${HOME}/tmp"
  export TESTDIR="$(mktemp -d "${HOME}/tmp/${PROJNAME}.XXXXXX")"
  export DDEV_NONINTERACTIVE=true
  export DDEV_NO_INSTRUMENTATION=true
  ddev delete -Oy "${PROJNAME}" >/dev/null 2>&1 || true
  cd "${TESTDIR}"

  mkdir -p "${TESTDIR}/web"
  run ddev config --project-name="${PROJNAME}" --project-tld=ddev.site \
    --project-type=php --docroot=web
  assert_success
  run ddev start -y
  assert_success
}

health_checks() {
  # The emulator answers on its own health endpoint...
  run ddev exec curl -sf http://floci-aws:4566/_floci/health
  assert_success

  # ...and on the LocalStack-compatible one, because parity is on by default.
  run ddev exec curl -sf http://floci-aws:4566/_localstack/health
  assert_success

  # The web container is pointed at it without any application change.
  run ddev exec printenv AWS_ENDPOINT_URL
  assert_success
  assert_output "http://floci-aws:4566"

  # Both default buckets are created by the shipped init hook on every start.
  run ddev floci-aws aws s3 ls
  assert_success
  assert_output --partial "public"
  assert_output --partial "private"
  run ddev exec printenv AWS_BUCKET
  assert_success
  assert_output "public"

  # An in-process service round-trips through the bundled AWS CLI.
  run ddev floci-aws aws s3 mb s3://health-check
  assert_success
  run ddev floci-aws aws s3 ls
  assert_success
  assert_output --partial "health-check"
}

teardown() {
  set -eu -o pipefail
  ddev delete -Oy "${PROJNAME}" >/dev/null 2>&1
  # Persist TESTDIR if running inside GitHub Actions. Useful for uploading test result artifacts
  if [ -n "${GITHUB_ENV:-}" ]; then
    [ -e "${GITHUB_ENV:-}" ] && echo "TESTDIR=${HOME}/tmp/${PROJNAME}" >> "${GITHUB_ENV}"
  else
    [ "${TESTDIR}" != "" ] && rm -rf "${TESTDIR}"
  fi
}

@test "install from directory" {
  set -eu -o pipefail
  echo "# ddev add-on get ${DIR} with project ${PROJNAME} in $(pwd)" >&3
  run ddev add-on get "${DIR}"
  assert_success
  run ddev restart -y
  assert_success
  health_checks
}

@test "the S3, DynamoDB, SQS and Secrets Manager APIs behave" {
  set -eu -o pipefail
  run ddev add-on get "${DIR}"
  assert_success
  run ddev restart -y
  assert_success

  run ddev floci-aws aws s3 mb s3://uploads
  assert_success
  run ddev floci-aws aws s3 ls
  assert_success
  assert_output --partial "uploads"

  run ddev floci-aws aws dynamodb create-table --table-name sessions \
    --attribute-definitions AttributeName=pk,AttributeType=S \
    --key-schema AttributeName=pk,KeyType=HASH --billing-mode PAY_PER_REQUEST
  assert_success
  run ddev floci-aws aws dynamodb list-tables
  assert_success
  assert_output --partial "sessions"

  run ddev floci-aws aws sqs create-queue --queue-name jobs
  assert_success
  # The queue URL must name the container, not localhost, or the web container
  # could never post to it. This is what FLOCI_HOSTNAME buys.
  assert_output --partial "floci-aws:4566"

  run ddev floci-aws aws secretsmanager create-secret --name app/key --secret-string s3cret
  assert_success
  run ddev floci-aws aws secretsmanager get-secret-value --secret-id app/key
  assert_success
  assert_output --partial "s3cret"
}

@test "the web container reaches the emulator with no explicit endpoint" {
  set -eu -o pipefail
  run ddev add-on get "${DIR}"
  assert_success
  run ddev restart -y
  assert_success

  run ddev floci-aws aws s3 mb s3://from-web
  assert_success

  # The point of the web override file: an SDK inside the web container finds
  # the emulator from the environment alone, with no endpoint in application
  # code.
  #
  # Checked without relying on unsigned S3 access. This assertion used to be a
  # bare `curl -sf "${AWS_ENDPOINT_URL}/from-web"`, which worked only while
  # FLOCI_AWS_S3_ENFORCE_AUTH defaulted to false; it now defaults to true, so an
  # unsigned bucket read is correctly refused and that assertion was asserting
  # the old default.
  #
  # The health endpoint needs no credentials regardless, so it proves the
  # variable points at a live emulator…
  run ddev exec sh -c 'curl -sf "${AWS_ENDPOINT_URL}/_floci/health"'
  assert_success

  # …and a 403 rather than a 404 on the bucket proves the same endpoint routes
  # to S3, with enforcement doing its job.
  run ddev exec sh -c 'curl -s -o /dev/null -w "%{http_code}" "${AWS_ENDPOINT_URL}/from-web"'
  assert_success
  assert_output "403"

  run ddev exec printenv AWS_ACCESS_KEY_ID
  assert_success
  assert_output "test"
  run ddev exec printenv AWS_DEFAULT_REGION
  assert_success
  assert_output "us-east-1"
}

@test "the public bucket is world-readable but not world-writable" {
  set -eu -o pipefail
  run ddev add-on get "${DIR}"
  assert_success
  run ddev restart -y
  assert_success

  # Written signed, with no per-object ACL — the bucket policy is what makes it
  # readable, so this also proves the application does not have to remember to
  # mark each upload public.
  run ddev floci-aws aws s3api put-object --bucket public --key img.png --body /etc/hostname
  assert_success

  # Readable with no credentials at all, from inside the project…
  run ddev exec sh -c 'curl -s -o /dev/null -w "%{http_code}" "${AWS_ENDPOINT_URL}/public/img.png"'
  assert_success
  assert_output "200"

  # …and from the host through ddev-router, which is what an <img src> in a
  # browser actually hits.
  url="$(ddev exec printenv AWS_PUBLIC_BUCKET_URL | tr -d '\r')"
  run curl -sk -o /dev/null -w "%{http_code}" "${url}/img.png"
  assert_success
  assert_output "200"

  # Writing still needs credentials.
  run curl -sk -o /dev/null -w "%{http_code}" -X PUT --data x "${url}/evil.png"
  assert_success
  assert_output "403"

  # And the bucket is not publicly listable — that is a misconfiguration, not a
  # feature, so assert it stays off.
  run curl -sk -o /dev/null -w "%{http_code}" "${url}"
  assert_success
  assert_output "403"
}

@test "the public bucket opts out of S3 Block Public Access" {
  set -eu -o pipefail
  run ddev add-on get "${DIR}"
  assert_success
  run ddev restart -y
  assert_success

  # Floci 2.5.0 enforces the default S3 Block Public Access on a bucket nobody
  # configured, and that default's BlockPublicPolicy setting rejects a policy
  # granting public access — so the policy the shipped hook applies would come
  # back AccessDenied and the bucket would stay private. The hook removes the
  # bucket's Block Public Access configuration first, so it reports none.
  #
  # The check sits outside the auth-enforcement switch, so it applies even with
  # FLOCI_AWS_S3_ENFORCE_AUTH off.
  run ddev floci-aws aws s3api get-public-access-block --bucket public
  assert_failure
  assert_output --partial "NoSuchPublicAccessBlockConfiguration"

  # The consequence of that is the behaviour the add-on promises: an object in
  # the public bucket is readable with no credentials at all.
  run ddev floci-aws aws s3api put-object --bucket public --key img.png --body /etc/hostname
  assert_success
  run ddev exec sh -c 'curl -s -o /dev/null -w "%{http_code}" "${AWS_ENDPOINT_URL}/public/img.png"'
  assert_success
  assert_output "200"

  # A bucket the add-on does not create keeps Floci's default, so it reports a
  # Block Public Access configuration where the public bucket reports none.
  run ddev floci-aws aws s3api create-bucket --bucket other
  assert_success
  run ddev floci-aws aws s3api get-public-access-block --bucket other
  assert_success
  assert_output --partial "BlockPublicPolicy"
}

@test "signed listing of the public bucket works even with anonymous listing off" {
  set -eu -o pipefail
  run ddev add-on get "${DIR}"
  assert_success
  run ddev restart -y
  assert_success
  run ddev floci-aws aws s3api put-object --bucket public --key a.png --body /etc/hostname
  assert_success
  run ddev floci-aws aws s3api put-object --bucket public --key sub/c.png --body /etc/hostname
  assert_success

  # The distinction that matters: blocking ANONYMOUS listing must not block an
  # SDK holding the project's credentials. Drupal's Media Library and s3fs
  # browse with a signed ListObjectsV2 using prefix+delimiter, so assert that
  # exact shape keeps working — including the CommonPrefixes that make folders.
  run ddev floci-aws aws s3api list-objects-v2 --bucket public --prefix "" --delimiter "/"
  assert_success
  assert_output --partial '"Key": "a.png"'
  assert_output --partial '"Prefix": "sub/"'

  run ddev floci-aws aws s3 ls s3://public/ --recursive
  assert_success
  assert_output --partial "sub/c.png"
}

@test "anonymous listing of the public bucket can be switched on" {
  set -eu -o pipefail
  run ddev add-on get "${DIR}"
  assert_success
  ddev dotenv set .ddev/.env.floci-aws --floci-aws-public-bucket-list=true
  run ddev restart -y
  assert_success

  run ddev exec sh -c 'curl -s -o /dev/null -w "%{http_code}" "${AWS_ENDPOINT_URL}/public?list-type=2"'
  assert_success
  assert_output "200"

  # Turning listing on must not turn writing on, nor touch the private bucket.
  run ddev exec sh -c 'curl -s -o /dev/null -w "%{http_code}" -X PUT --data x "${AWS_ENDPOINT_URL}/public/evil.png"'
  assert_success
  assert_output "403"
  run ddev exec sh -c 'curl -s -o /dev/null -w "%{http_code}" "${AWS_ENDPOINT_URL}/private?list-type=2"'
  assert_success
  assert_output "403"
}

@test "the private bucket is owner-only, and presigned URLs get in" {
  set -eu -o pipefail
  run ddev add-on get "${DIR}"
  assert_success
  run ddev restart -y
  assert_success

  run ddev floci-aws aws s3api put-object --bucket private --key doc.pdf --body /etc/hostname
  assert_success

  # Nothing unsigned gets in, from either side.
  run ddev exec sh -c 'curl -s -o /dev/null -w "%{http_code}" "${AWS_ENDPOINT_URL}/private/doc.pdf"'
  assert_success
  assert_output "403"
  run curl -sk -o /dev/null -w "%{http_code}" "https://${PROJNAME}.ddev.site:4567/private/doc.pdf"
  assert_success
  assert_output "403"

  # Signed access works.
  run ddev floci-aws aws s3api head-object --bucket private --key doc.pdf
  assert_success

  # A presigned URL signed against the router is fetchable from the host with
  # no credentials — the Flysystem case — and the signature is really checked.
  presigned="$(ddev floci-aws aws s3 presign s3://private/doc.pdf --expires-in 3600 \
    --endpoint-url "https://${PROJNAME}.ddev.site:4567" | tail -n1 | tr -d '\r')"
  run curl -sk -o /dev/null -w "%{http_code}" "${presigned}"
  assert_success
  assert_output "200"
  # A presigned URL whose signature does not verify is refused. Only the
  # signature is corrupted: replacing the whole query string would trip the
  # parameter-completeness check instead, which answers 400
  # AuthorizationQueryParametersError — a different refusal from the one this
  # asserts.
  tampered="$(printf '%s' "${presigned}" | sed 's/X-Amz-Signature=[^&]*/X-Amz-Signature=deadbeef/')"
  run curl -sk -o /dev/null -w "%{http_code}" "${tampered}"
  assert_success
  assert_output "403"
}

@test "the public bucket policy is repaired on every start" {
  set -eu -o pipefail
  run ddev add-on get "${DIR}"
  assert_success
  run ddev restart -y
  assert_success
  run ddev floci-aws aws s3api put-object --bucket public --key img.png --body /etc/hostname
  assert_success

  url="$(ddev exec printenv AWS_PUBLIC_BUCKET_URL | tr -d '\r')"
  run ddev floci-aws aws s3api delete-bucket-policy --bucket public
  assert_success
  run curl -sk -o /dev/null -w "%{http_code}" "${url}/img.png"
  assert_success
  assert_output "403"

  # The hook reapplies it, so a bucket someone broke by hand comes back.
  run ddev restart -y
  assert_success
  run curl -sk -o /dev/null -w "%{http_code}" "${url}/img.png"
  assert_success
  assert_output "200"
}

@test "both buckets can be renamed or skipped" {
  set -eu -o pipefail
  run ddev add-on get "${DIR}"
  assert_success
  ddev dotenv set .ddev/.env.floci-aws --floci-aws-public-bucket=assets --floci-aws-private-bucket=vault
  run ddev restart -y
  assert_success
  run ddev floci-aws aws s3 ls
  assert_success
  assert_output --partial "assets"
  assert_output --partial "vault"

  # The policy follows the rename, not the old name.
  run ddev floci-aws aws s3api put-object --bucket assets --key x.png --body /etc/hostname
  assert_success
  url="$(ddev exec printenv AWS_PUBLIC_BUCKET_URL | tr -d '\r')"
  assert_equal "${url}" "https://${PROJNAME}.ddev.site:4567/assets"
  run curl -sk -o /dev/null -w "%{http_code}" "${url}/x.png"
  assert_success
  assert_output "200"

  # An empty name skips that bucket entirely. The volume has to go too, or the
  # buckets from earlier in this test survive and prove nothing.
  ddev dotenv set .ddev/.env.floci-aws --floci-aws-private-bucket=""
  run ddev floci-aws reset -y
  assert_success
  run ddev restart -y
  assert_success
  run ddev floci-aws aws s3 ls
  assert_success
  assert_output --partial "assets"
  refute_output --partial "vault"
}

@test "the buckets honour a non-default region" {
  set -eu -o pipefail
  run ddev add-on get "${DIR}"
  assert_success
  # Every region except us-east-1 needs a LocationConstraint on create-bucket,
  # and passing one FOR us-east-1 is an error — so the hook branches, and both
  # sides of that branch need exercising.
  ddev dotenv set .ddev/.env.floci-aws --floci-aws-region=eu-west-1
  run ddev restart -y
  assert_success
  run ddev floci-aws aws s3 ls
  assert_success
  assert_output --partial "public"
  assert_output --partial "private"
}

@test "turning auth enforcement off warns and opens everything" {
  set -eu -o pipefail
  run ddev add-on get "${DIR}"
  assert_success
  ddev dotenv set .ddev/.env.floci-aws --floci-aws-s3-enforce-auth=false
  run ddev restart -y
  assert_success

  # The bucket names now imply a boundary that is not there, so the hook has to
  # say so on every start.
  run ddev floci-aws logs
  assert_success
  assert_output --partial "S3 auth enforcement is off"

  # And it really is off: the private bucket answers an unsigned read.
  run ddev floci-aws aws s3api put-object --bucket private --key doc.pdf --body /etc/hostname
  assert_success
  run ddev exec sh -c 'curl -s -o /dev/null -w "%{http_code}" "${AWS_ENDPOINT_URL}/private/doc.pdf"'
  assert_success
  assert_output "200"
}

@test "init hooks in ready.d run on start" {
  set -eu -o pipefail
  run ddev add-on get "${DIR}"
  assert_success

  cat > "${TESTDIR}/.ddev/floci-aws/init/ready.d/10-test.sh" <<'SH'
#!/bin/sh
set -eu
aws s3api create-bucket --bucket init-created 2>/dev/null || true
SH
  chmod +x "${TESTDIR}/.ddev/floci-aws/init/ready.d/10-test.sh"

  run ddev restart -y
  assert_success
  run ddev floci-aws aws s3 ls
  assert_success
  assert_output --partial "init-created"
}

@test "state survives a restart and 'ddev floci-aws reset' clears it" {
  set -eu -o pipefail
  run ddev add-on get "${DIR}"
  assert_success
  run ddev restart -y
  assert_success

  run ddev floci-aws aws s3 mb s3://persisted
  assert_success

  # hybrid storage flushes asynchronously; give it a moment before cycling.
  sleep 8
  run ddev restart -y
  assert_success
  run ddev floci-aws aws s3 ls
  assert_success
  assert_output --partial "persisted"

  run ddev floci-aws reset -y
  assert_success
  run ddev restart -y
  assert_success
  run ddev floci-aws aws s3 ls
  assert_success
  refute_output --partial "persisted"
}

@test "memory storage mode starts clean every time" {
  set -eu -o pipefail
  run ddev add-on get "${DIR}"
  assert_success
  ddev dotenv set .ddev/.env.floci-aws --floci-aws-storage-mode=memory
  run ddev restart -y
  assert_success

  run ddev floci-aws aws s3 mb s3://ephemeral
  assert_success
  run ddev restart -y
  assert_success
  run ddev floci-aws aws s3 ls
  assert_success
  refute_output --partial "ephemeral"
}

@test "'ddev floci-aws url' reports both endpoints and the host one answers" {
  set -eu -o pipefail
  run ddev add-on get "${DIR}"
  assert_success
  run ddev restart -y
  assert_success

  run ddev floci-aws url --internal
  assert_success
  assert_output "http://floci-aws:4566"

  host_url="$(ddev floci-aws url --host)"
  run curl -sfk "${host_url}/_floci/health"
  assert_success

  run ddev floci-aws health
  assert_success
}

@test "the add-on works without the Docker socket mount" {
  set -eu -o pipefail
  run ddev add-on get "${DIR}"
  assert_success
  rm "${TESTDIR}/.ddev/docker-compose.floci-aws-docker.yaml"
  run ddev restart -y
  assert_success

  # Everything in-process must still be fine; only Lambda/RDS/etc. are lost.
  run ddev floci-aws aws s3 mb s3://no-socket
  assert_success
  run ddev floci-aws aws dynamodb list-tables
  assert_success
}

@test "add-on removes cleanly" {
  set -eu -o pipefail
  run ddev add-on get "${DIR}"
  assert_success
  run ddev restart -y
  assert_success
  run ddev add-on remove floci-aws
  assert_success
  assert_file_not_exist "${TESTDIR}/.ddev/docker-compose.floci-aws.yaml"
  assert_file_not_exist "${TESTDIR}/.ddev/docker-compose.floci-aws-web.yaml"
  assert_file_not_exist "${TESTDIR}/.ddev/floci-aws"
  run ddev restart -y
  assert_success
}

@test "removal takes the shipped default-buckets hook with it" {
  set -eu -o pipefail
  run ddev add-on get "${DIR}"
  assert_success
  assert_file_exist "${TESTDIR}/.ddev/floci-aws/init/ready.d/10-default-buckets.sh"
  run ddev add-on remove floci-aws
  assert_success
  # It ships with the add-on, so it is not one of "your own init scripts" and
  # must not keep the directory alive.
  assert_file_not_exist "${TESTDIR}/.ddev/floci-aws"
}

@test "removal keeps init scripts the user wrote" {
  set -eu -o pipefail
  run ddev add-on get "${DIR}"
  assert_success
  echo '#!/bin/sh' > "${TESTDIR}/.ddev/floci-aws/init/ready.d/50-mine.sh"
  run ddev add-on remove floci-aws
  assert_success
  assert_file_exist "${TESTDIR}/.ddev/floci-aws/init/ready.d/50-mine.sh"
  rm -rf "${TESTDIR}/.ddev/floci-aws"
}

# bats test_tags=release
@test "install from release" {
  set -eu -o pipefail
  echo "# ddev add-on get ${GITHUB_REPO} with project ${PROJNAME} in $(pwd)" >&3
  run ddev add-on get "${GITHUB_REPO}"
  assert_success
  run ddev restart -y
  assert_success
  health_checks
}
