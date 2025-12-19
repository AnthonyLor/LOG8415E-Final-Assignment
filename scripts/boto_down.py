#!/usr/bin/env python3
"""
boto_down.py — Cleanup for LOG8415E Final Assignment (Gatekeeper + Proxy + MySQL cluster)

This script:
1) Terminates all EC2 instances tagged Project=<PROJECT_TAG>
2) Deletes the security groups created by boto_up (those tagged Project=<PROJECT_TAG>)
3) Removes local inventory files (optional)

Required env:
- AWS_DEFAULT_REGION (or AWS_REGION)
Optional env:
- PROJECT_TAG (default "final_assignment")
"""

import os
from pathlib import Path
import boto3


def main() -> None:
    region = os.environ.get("AWS_DEFAULT_REGION") or os.environ.get("AWS_REGION")
    project = os.environ.get("PROJECT_TAG", "final_assignment")

    if not region:
        raise SystemExit("Please export AWS_DEFAULT_REGION (or AWS_REGION).")

    ec2 = boto3.client("ec2", region_name=region)

    print(f"Region: {region}")
    print(f"Project tag: {project}")
    print("Fetching instances...")

    # 1) Terminate instances by Project tag (safe & simple)
    resp = ec2.describe_instances(
        Filters=[
            {"Name": "tag:Project", "Values": [project]},
            {"Name": "instance-state-name", "Values": ["pending", "running", "stopping", "stopped"]},
        ]
    )

    instance_ids = [
        it["InstanceId"]
        for r in resp["Reservations"]
        for it in r["Instances"]
    ]

    if instance_ids:
        print(f"Terminating instances ({len(instance_ids)}): {instance_ids}")
        ec2.terminate_instances(InstanceIds=instance_ids)
        ec2.get_waiter("instance_terminated").wait(InstanceIds=instance_ids)
        print("Instances terminated.")
    else:
        print("No instances found to terminate.")

    # 2) Delete SGs created for this project (tagged Project=...)
    print("Fetching security groups...")
    vpcs = ec2.describe_vpcs(Filters=[{"Name": "isDefault", "Values": ["true"]}])["Vpcs"]
    if not vpcs:
        print("No default VPC found; skipping SG deletion.")
    else:
        vpc_id = vpcs[0]["VpcId"]
        sgs = ec2.describe_security_groups(
            Filters=[
                {"Name": "vpc-id", "Values": [vpc_id]},
                {"Name": "tag:Project", "Values": [project]},
            ]
        )["SecurityGroups"]

        # IMPORTANT: can't delete the default SG, and we should delete project SGs only
        if not sgs:
            print("No project security groups found to delete.")
        else:
            # Best effort: delete non-default groups
            for sg in sgs:
                sg_id = sg["GroupId"]
                sg_name = sg.get("GroupName", "")
                if sg_name == "default":
                    continue
                try:
                    ec2.delete_security_group(GroupId=sg_id)
                    print(f"Deleted SG: {sg_name} ({sg_id})")
                except Exception as e:
                    print(f"Could not delete SG {sg_name} ({sg_id}): {e}")

    # 3) Local cleanup (optional)
    print("Cleaning up local files...")
    for p in [
        Path("scripts/inventory.json"),
        Path("scripts/gatekeeper_ip.txt"),
    ]:
        try:
            p.unlink()
            print(f"Removed {p}")
        except FileNotFoundError:
            pass

    print("Cleanup complete.")


if __name__ == "__main__":
    main()
