import json
import os
import sys

import index


def main():
    test_id = os.environ.get("TEST_ID")
    bucket = os.environ.get("S3_BUCKET")
    container_count = int(os.environ.get("CONTAINER_COUNT", "1"))
    threads_per_container = int(os.environ.get("THREADS_PER_CONTAINER", "0"))
    rampup = int(os.environ.get("RAMPUP", "0"))
    duration = int(os.environ.get("DURATION", "0"))

    # Multi-region config: JSON string like {"us-east-1":50,"us-east-2":32,...}
    regions_config_str = os.environ.get("REGIONS_CONFIG", "")
    regions_config = {}
    if regions_config_str:
        try:
            regions_config = json.loads(regions_config_str)
        except json.JSONDecodeError:
            print(f"WARNING: Could not parse REGIONS_CONFIG: {regions_config_str}", file=sys.stderr)

    if not test_id or not bucket:
        print("TEST_ID and S3_BUCKET are required", file=sys.stderr)
        sys.exit(1)

    event = {
        "testId": test_id,
        "bucket": bucket,
        "containerCount": container_count,
        "threadsPerContainer": threads_per_container,
        "rampup": rampup,
        "duration": duration,
        "regionsConfig": regions_config,
    }

    result = index.handler(event, None)
    print(json.dumps(result, default=str))

    status = result.get("statusCode", 200)
    if isinstance(status, int) and status >= 400:
        sys.exit(1)


if __name__ == "__main__":
    main()
