#!/usr/bin/env bats
# Runs fargate-park against tests/bin/aws, a stand-in for the aws CLI.
# Run with: bats tests/

setup() {
  ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
  PATH="$ROOT/tests/bin:$PATH"
  FAKE_AWS_LOG="$BATS_TEST_TMPDIR/aws.log"
  : > "$FAKE_AWS_LOG"
  export PATH FAKE_AWS_LOG
}

fp() {
  "$ROOT/fargate-park" "$@" --cluster demo --profile test --region us-east-1
}

# Nothing that changes the account was called.
assert_no_writes() {
  if grep -E '^(ecs update-service|ssm put-parameter|ssm delete-parameter)' "$FAKE_AWS_LOG"; then
    echo "a write ran after a failed read" >&2
    return 1
  fi
}

@test "status: a denied service list fails with aws's message" {
  FAKE_LIST=denied run fp status
  [ "$status" -ne 0 ]
  [[ "$output" == *"AccessDeniedException"* ]]
  [[ "$output" == *"cannot list the services in demo"* ]]
  [[ "$output" != *"no services in demo"* ]]
}

@test "status: an empty cluster still reports no services" {
  FAKE_LIST=empty run fp status
  [ "$status" -eq 0 ]
  [ "$output" = "no services in demo" ]
}

@test "park: a denied service list fails and changes nothing" {
  FAKE_LIST=denied run fp park
  [ "$status" -ne 0 ]
  [[ "$output" == *"AccessDeniedException"* ]]
  [[ "$output" == *"cannot list the services in demo. Nothing was changed."* ]]
  [[ "$output" != *"no services to park"* ]]
  assert_no_writes
}

@test "park: an empty cluster still exits 0 with no services to park" {
  FAKE_LIST=empty run fp park
  [ "$status" -eq 0 ]
  [ "$output" = "no services to park" ]
}

@test "park: --only does not list the cluster" {
  FAKE_LIST=denied run fp park --only api --dry-run
  [ "$status" -eq 0 ]
  run grep -q '^ecs list-services' "$FAKE_AWS_LOG"
  [ "$status" -ne 0 ]
}

@test "park: services are listed, recorded and scaled to zero" {
  FAKE_LIST=ok run fp park
  [ "$status" -eq 0 ]
  [[ "$output" == *"recording 2 service(s)"* ]]
  grep -q '^ecs update-service .*--service api --desired-count 0' "$FAKE_AWS_LOG"
  grep -q '^ecs update-service .*--service web --desired-count 0' "$FAKE_AWS_LOG"
}

@test "park: an unreadable earlier record stops the park before it is overwritten" {
  FAKE_LIST=ok FAKE_SSM_MAIN=denied run fp park
  [ "$status" -ne 0 ]
  [[ "$output" == *"AccessDeniedException"* ]]
  [[ "$output" == *"cannot read /fargate-park/demo"* ]]
  assert_no_writes
}

@test "park --with-nat: unreadable subnets fail instead of skipping the NAT" {
  FAKE_LIST=ok FAKE_SUBNETS=denied run fp park --with-nat
  [ "$status" -ne 0 ]
  [[ "$output" == *"AccessDeniedException"* ]]
  [[ "$output" != *"no available NAT gateway"* ]]
  assert_no_writes
}

@test "park --with-alb: unreadable target groups fail instead of skipping the balancer" {
  FAKE_LIST=ok FAKE_TGS=denied run fp park --with-alb
  [ "$status" -ne 0 ]
  [[ "$output" == *"AccessDeniedException"* ]]
  [[ "$output" == *"cannot find the load balancer"* ]]
  [[ "$output" != *"no load balancer reachable"* ]]
  assert_no_writes
}

@test "park --with-alb: services with no balancer still park" {
  FAKE_LIST=ok FAKE_TGS=none run fp park --with-alb --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"no load balancer reachable"* ]]
  [[ "$output" == *"recording 2 service(s)"* ]]
}

@test "status: an unreadable park record fails instead of reading as not parked" {
  FAKE_LIST=ok FAKE_SSM_MAIN=denied run fp status
  [ "$status" -ne 0 ]
  [[ "$output" == *"cannot read /fargate-park/demo"* ]]
  [[ "$output" != *"not parked by this tool"* ]]
}

@test "status: a missing park record reads as not parked" {
  FAKE_LIST=ok run fp status
  [ "$status" -eq 0 ]
  [[ "$output" == *"no park state at /fargate-park/demo (not parked by this tool)"* ]]
}

@test "unpark: an unreadable load balancer record fails before any service scales" {
  FAKE_SSM_MAIN='{"services":{"api":1}}' FAKE_SSM_ALB=denied run fp unpark
  [ "$status" -ne 0 ]
  [[ "$output" == *"cannot read /fargate-park/demo-alb"* ]]
  assert_no_writes
}

@test "unpark: an unreadable service record fails instead of restoring the balancer alone" {
  FAKE_SSM_MAIN=denied FAKE_SSM_ALB='{"alb":{"name":"x"}}' run fp unpark
  [ "$status" -ne 0 ]
  [[ "$output" == *"cannot read /fargate-park/demo"* ]]
  [[ "$output" != *"restoring the load balancer only"* ]]
  assert_no_writes
}

@test "unpark: services come back from the record" {
  FAKE_SSM_MAIN='{"services":{"api":1,"web":2}}' run fp unpark
  [ "$status" -eq 0 ]
  grep -q '^ecs update-service .*--service api --desired-count 1' "$FAKE_AWS_LOG"
  grep -q '^ecs update-service .*--service web --desired-count 2' "$FAKE_AWS_LOG"
}
