#!/usr/bin/env python3
"""
boto_down.py — Cleanup for LOG8415E Final Assignment (Gatekeeper + Proxy + MySQL cluster + NAT)

Cleans up what the NAT-enabled boto_up.py creates:

1) Terminates all EC2 instances tagged Project=<PROJECT_TAG>
2) Deletes NAT Gateway + releases its Elastic IP (AllocationId)
3) Deletes the private route table (and its associations)
4) Deletes the private subnet
5) Deletes security groups tagged Project=<PROJECT_TAG>
6) Removes local inventory files (optional)

Required env:
- AWS_DEFAULT_REGION (or AWS_REGION)

Optional env:
- PROJECT_TAG (default "final_assignment")
"""

import os
import time
from pathlib import Path

import boto3
from botocore.exceptions import ClientError


def safe_get_inventory(project: str):
    inv_path = Path("scripts/inventory.json")
    if not inv_path.exists():
        return None
    try:
        import json

        inv = json.loads(inv_path.read_text(encoding="utf-8"))
        # If inventory is from a different project tag, still allow but warn
        if inv.get("project") and inv.get("project") != project:
            print(f"⚠️ inventory.json project={inv.get('project')} != env PROJECT_TAG={project}")
        return inv
    except Exception as e:
        print(f"⚠️ Could not parse {inv_path}: {e}")
        return None


def wait_nat_deleted(ec2, nat_id: str, timeout_sec: int = 600) -> None:
    start = time.time()
    while True:
        try:
            ng = ec2.describe_nat_gateways(NatGatewayIds=[nat_id])["NatGateways"][0]
            state = ng["State"]
            if state == "deleted":
                return
            if state == "failed":
                # treat as terminal too (still may exist, but can't become available)
                return
            if time.time() - start > timeout_sec:
                print(f"⚠️ Timeout waiting for NAT {nat_id} to delete (state={state}).")
                return
            print(f"     NAT state={state} ... waiting 10s")
            time.sleep(10)
        except ClientError as e:
            # If it's already gone
            if "NatGatewayNotFound" in str(e) or "InvalidNatGatewayID.NotFound" in str(e):
                return
            raise


def main() -> None:
    region = os.environ.get("AWS_DEFAULT_REGION") or os.environ.get("AWS_REGION")
    project = os.environ.get("PROJECT_TAG", "final_assignment")

    if not region:
        raise SystemExit("Please export AWS_DEFAULT_REGION (or AWS_REGION).")

    ec2 = boto3.client("ec2", region_name=region)

    print(f"Region: {region}")
    print(f"Project tag: {project}")

    inv = safe_get_inventory(project)
    network = (inv or {}).get("network", {}) if inv else {}

    # 1) Terminate instances by Project tag (safe & simple)
    print("Fetching instances...")
    resp = ec2.describe_instances(
        Filters=[
            {"Name": "tag:Project", "Values": [project]},
            {"Name": "instance-state-name", "Values": ["pending", "running", "stopping", "stopped"]},
        ]
    )
    instance_ids = [it["InstanceId"] for r in resp["Reservations"] for it in r["Instances"]]

    if instance_ids:
        print(f"Terminating instances ({len(instance_ids)}): {instance_ids}")
        ec2.terminate_instances(InstanceIds=instance_ids)
        ec2.get_waiter("instance_terminated").wait(InstanceIds=instance_ids)
        print("Instances terminated.")
    else:
        print("No instances found to terminate.")

    # Best-effort: find default VPC (we created resources inside it)
    vpcs = ec2.describe_vpcs(Filters=[{"Name": "isDefault", "Values": ["true"]}])["Vpcs"]
    vpc_id = vpcs[0]["VpcId"] if vpcs else None
    if not vpc_id:
        print("No default VPC found; skipping NAT/subnet/SG deletion that depends on VPC.")
    else:
        print(f"Default VPC: {vpc_id}")

        # 2) Delete NAT gateway + release EIP allocation
        nat_id = network.get("nat_gateway_id")
        eip_alloc_id = network.get("nat_eip_allocation_id")

        # If inventory missing, try to discover NAT by tags in the VPC
        if not nat_id:
            try:
                ngs = ec2.describe_nat_gateways(
                    Filter=[
                        {"Name": "vpc-id", "Values": [vpc_id]},
                        {"Name": "tag:Project", "Values": [project]},
                    ]
                )["NatGateways"]
                # pick one (there should be only one)
                if ngs:
                    nat_id = ngs[0]["NatGatewayId"]
                    # try to extract allocation id
                    addrs = ngs[0].get("NatGatewayAddresses", [])
                    if addrs and not eip_alloc_id:
                        eip_alloc_id = addrs[0].get("AllocationId")
            except Exception as e:
                print(f"⚠️ Could not discover NAT gateways by tag: {e}")

        if nat_id:
            print(f"Deleting NAT Gateway: {nat_id}")
            try:
                ec2.delete_nat_gateway(NatGatewayId=nat_id)
            except ClientError as e:
                if "InvalidNatGatewayID.NotFound" in str(e):
                    print("     NAT already deleted.")
                else:
                    print(f"     ⚠️ Could not delete NAT {nat_id}: {e}")

            # NAT deletion is async
            wait_nat_deleted(ec2, nat_id)
            print("NAT delete requested/complete.")

        # Release EIP allocation after NAT is gone
        if eip_alloc_id:
            print(f"Releasing EIP allocation: {eip_alloc_id}")
            try:
                ec2.release_address(AllocationId=eip_alloc_id)
                print("EIP released.")
            except ClientError as e:
                if "InvalidAllocationID.NotFound" in str(e):
                    print("     EIP allocation already released.")
                else:
                    print(f"     ⚠️ Could not release EIP {eip_alloc_id}: {e}")

        # 3) Delete private route table (and associations)
        private_rt_id = network.get("private_route_table_id")

        # If inventory missing, discover RT by tag
        if not private_rt_id:
            try:
                rts = ec2.describe_route_tables(
                    Filters=[
                        {"Name": "vpc-id", "Values": [vpc_id]},
                        {"Name": "tag:Project", "Values": [project]},
                    ]
                )["RouteTables"]
                # choose one that looks like our private RT (has a nat-gateway route)
                for rt in rts:
                    for route in rt.get("Routes", []):
                        if route.get("NatGatewayId"):
                            private_rt_id = rt["RouteTableId"]
                            break
                    if private_rt_id:
                        break
            except Exception as e:
                print(f"⚠️ Could not discover private route table by tag: {e}")

        if private_rt_id:
            print(f"Deleting private route table: {private_rt_id}")
            try:
                rt = ec2.describe_route_tables(RouteTableIds=[private_rt_id])["RouteTables"][0]

                # Disassociate any explicit subnet associations (can't delete RT while associated)
                for assoc in rt.get("Associations", []):
                    assoc_id = assoc.get("RouteTableAssociationId")
                    # main association can't be disassociated
                    if assoc.get("Main"):
                        continue
                    if assoc_id:
                        try:
                            ec2.disassociate_route_table(AssociationId=assoc_id)
                            print(f"     Disassociated: {assoc_id}")
                        except ClientError as e:
                            print(f"     ⚠️ Could not disassociate {assoc_id}: {e}")

                # Now delete route table
                ec2.delete_route_table(RouteTableId=private_rt_id)
                print("Private route table deleted.")
            except ClientError as e:
                if "InvalidRouteTableID.NotFound" in str(e):
                    print("     Route table already deleted.")
                else:
                    print(f"     ⚠️ Could not delete route table {private_rt_id}: {e}")

        # 4) Delete private subnet
        private_subnet_id = network.get("private_subnet_id")

        # If inventory missing, discover subnet by tag
        if not private_subnet_id:
            try:
                subs = ec2.describe_subnets(
                    Filters=[
                        {"Name": "vpc-id", "Values": [vpc_id]},
                        {"Name": "tag:Project", "Values": [project]},
                    ]
                )["Subnets"]
                # likely the one we created is named "<project>-private"
                if subs:
                    # pick one with MapPublicIpOnLaunch False if possible
                    subs_sorted = sorted(subs, key=lambda s: (s.get("MapPublicIpOnLaunch", True), s["SubnetId"]))
                    private_subnet_id = subs_sorted[0]["SubnetId"]
            except Exception as e:
                print(f"⚠️ Could not discover private subnet by tag: {e}")

        if private_subnet_id:
            print(f"Deleting private subnet: {private_subnet_id}")
            try:
                ec2.delete_subnet(SubnetId=private_subnet_id)
                print("Private subnet deleted.")
            except ClientError as e:
                if "InvalidSubnetID.NotFound" in str(e):
                    print("     Subnet already deleted.")
                else:
                    print(f"     ⚠️ Could not delete subnet {private_subnet_id}: {e}")

        # 5) Delete SGs created for this project (tagged Project=...)
        print("Fetching security groups...")
        sgs = ec2.describe_security_groups(
            Filters=[
                {"Name": "vpc-id", "Values": [vpc_id]},
                {"Name": "tag:Project", "Values": [project]},
            ]
        )["SecurityGroups"]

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

    # 6) Local cleanup (optional)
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
