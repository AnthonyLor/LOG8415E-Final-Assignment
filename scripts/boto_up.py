#!/usr/bin/env python3
"""
boto_up.py — Provision EC2 instances for LOG8415E Final Assignment (Gatekeeper + Proxy + MySQL cluster)
WITH a NAT Gateway so PRIVATE instances (Proxy/MySQL) can apt-get / curl without being public.

Creates:
- Public subnet: reuses ONE default subnet (already has IGW route in default VPC) for Gatekeeper + NAT Gateway
- Private subnet: NEW subnet (no public IP mapping) for Proxy + MySQL nodes
- NAT Gateway (in public subnet) + private route table (0.0.0.0/0 -> NAT)

Instances:
- 1x t2.large  Gatekeeper   (public subnet, public IP)
- 1x t2.large  Proxy        (private subnet, no public IP)
- 1x t2.micro  MySQL manager(private subnet, no public IP)
- 2x t2.micro  MySQL workers(private subnet, no public IP)

Outputs:
- scripts/inventory.json
- scripts/gatekeeper_ip.txt

Required env:
- KEY_NAME (existing EC2 key pair name)

Optional env:
- PROJECT_TAG (default "final_assignment")
- SSH_CIDR (default "0.0.0.0/0")  # better: yourIP/32
- GATEKEEPER_PORT (default 8080)
- PROXY_PORT (default 9000)

IMPORTANT:
- NAT Gateway costs money while running. Remember to delete it in boto_down.py.
"""

import json
import os
import time
import ipaddress
from pathlib import Path

import boto3
from botocore.exceptions import ClientError

# Use region from env/credentials chain (same as AWS CLI)
ec2 = boto3.client("ec2")
ssm = boto3.client("ssm")


# --------------------------
# VPC/Subnet helpers
# --------------------------

def get_default_vpc_id() -> str:
    vpcs = ec2.describe_vpcs(Filters=[{"Name": "isDefault", "Values": ["true"]}])["Vpcs"]
    if not vpcs:
        raise SystemExit("No default VPC found in this region.")
    return vpcs[0]["VpcId"]


def get_vpc_cidr(vpc_id: str) -> str:
    v = ec2.describe_vpcs(VpcIds=[vpc_id])["Vpcs"][0]
    return v["CidrBlock"]


def get_one_default_subnet_id(vpc_id: str) -> str:
    """
    Reuse ONE existing default subnet as the public subnet.
    In a default VPC, these subnets usually already route to the IGW.
    """
    subnets = ec2.describe_subnets(Filters=[{"Name": "vpc-id", "Values": [vpc_id]}])["Subnets"]
    if not subnets:
        raise SystemExit("No subnet found in the default VPC.")

    # Prefer one that maps public IPs on launch (typical "public" default subnet behavior)
    subs_sorted = sorted(subnets, key=lambda s: (not s.get("MapPublicIpOnLaunch", False), s["SubnetId"]))
    return subs_sorted[0]["SubnetId"]


def get_subnet_az(subnet_id: str) -> str:
    s = ec2.describe_subnets(SubnetIds=[subnet_id])["Subnets"][0]
    return s["AvailabilityZone"]


def list_existing_subnet_networks(vpc_id: str) -> list[ipaddress.IPv4Network]:
    subs = ec2.describe_subnets(Filters=[{"Name": "vpc-id", "Values": [vpc_id]}])["Subnets"]
    nets: list[ipaddress.IPv4Network] = []
    for s in subs:
        # Default VPC is IPv4; keep it simple for the assignment
        nets.append(ipaddress.ip_network(s["CidrBlock"]))
    return nets


def pick_free_subnet_cidr(vpc_cidr: str, used_networks: list[ipaddress.IPv4Network], new_prefix: int = 24) -> str:
    """
    Pick an unused subnet CIDR inside the VPC CIDR.
    IMPORTANT: we must avoid *overlaps*, not just exact string matches.
    This fixes the 'InvalidSubnet.Conflict' errors.
    """
    vpc_net = ipaddress.ip_network(vpc_cidr)

    # Iterate candidate /24s (or chosen prefix) inside the VPC CIDR
    for candidate in vpc_net.subnets(new_prefix=new_prefix):
        if all(not candidate.overlaps(u) for u in used_networks):
            return str(candidate)

    raise SystemExit(f"No free /{new_prefix} CIDR found inside VPC {vpc_cidr}. (Subnets full?)")


def get_igw_id_for_vpc(vpc_id: str) -> str:
    igws = ec2.describe_internet_gateways(
        Filters=[{"Name": "attachment.vpc-id", "Values": [vpc_id]}]
    )["InternetGateways"]
    if not igws:
        raise SystemExit("No Internet Gateway attached to this VPC (unexpected for default VPC).")
    return igws[0]["InternetGatewayId"]


def ensure_public_route(subnet_id: str, vpc_id: str, project: str) -> str:
    """
    Ensure the subnet has a route table associated that routes 0.0.0.0/0 -> IGW.
    Default VPC usually already has this, but we enforce it safely.

    Returns: route_table_id
    """
    igw_id = get_igw_id_for_vpc(vpc_id)

    # Route table already associated to this subnet?
    rts = ec2.describe_route_tables(
        Filters=[{"Name": "association.subnet-id", "Values": [subnet_id]}]
    )["RouteTables"]

    if rts:
        rt_id = rts[0]["RouteTableId"]
    else:
        # Create a route table and associate it
        rt_id = ec2.create_route_table(
            VpcId=vpc_id,
            TagSpecifications=[{
                "ResourceType": "route-table",
                "Tags": [{"Key": "Project", "Value": project}, {"Key": "Name", "Value": f"{project}-public-rt"}],
            }],
        )["RouteTable"]["RouteTableId"]
        ec2.associate_route_table(RouteTableId=rt_id, SubnetId=subnet_id)

    # Ensure 0.0.0.0/0 -> IGW route exists
    try:
        ec2.create_route(RouteTableId=rt_id, DestinationCidrBlock="0.0.0.0/0", GatewayId=igw_id)
    except ClientError as e:
        code = e.response.get("Error", {}).get("Code", "")
        if code not in {"RouteAlreadyExists", "InvalidRoute.Duplicate"}:
            raise

    # Ensure public subnet maps public IPs on launch (helpful for Gatekeeper)
    try:
        ec2.modify_subnet_attribute(SubnetId=subnet_id, MapPublicIpOnLaunch={"Value": True})
    except ClientError:
        # Not fatal; some org policies may prevent this
        pass

    return rt_id


def create_private_subnet(vpc_id: str, az: str, project: str) -> str:
    vpc_cidr = get_vpc_cidr(vpc_id)
    used_networks = list_existing_subnet_networks(vpc_id)
    cidr = pick_free_subnet_cidr(vpc_cidr, used_networks, new_prefix=24)

    subnet_id = ec2.create_subnet(
        VpcId=vpc_id,
        CidrBlock=cidr,
        AvailabilityZone=az,
        TagSpecifications=[{
            "ResourceType": "subnet",
            "Tags": [{"Key": "Project", "Value": project}, {"Key": "Name", "Value": f"{project}-private"}],
        }],
    )["Subnet"]["SubnetId"]

    # Private subnet: NO auto public IP mapping
    ec2.modify_subnet_attribute(SubnetId=subnet_id, MapPublicIpOnLaunch={"Value": False})
    return subnet_id


# --------------------------
# NAT helpers
# --------------------------

def create_nat_gateway(public_subnet_id: str, project: str) -> tuple[str, str]:
    """
    Create NAT GW in the public subnet, with an Elastic IP.
    Returns: (nat_gateway_id, eip_allocation_id)
    """
    eip_alloc = ec2.allocate_address(Domain="vpc")["AllocationId"]

    nat = ec2.create_nat_gateway(
        SubnetId=public_subnet_id,
        AllocationId=eip_alloc,
        TagSpecifications=[{
            "ResourceType": "natgateway",
            "Tags": [{"Key": "Project", "Value": project}, {"Key": "Name", "Value": f"{project}-nat"}],
        }],
    )["NatGateway"]
    nat_id = nat["NatGatewayId"]

    # Wait until NAT is available
    while True:
        ng = ec2.describe_nat_gateways(NatGatewayIds=[nat_id])["NatGateways"][0]
        state = ng["State"]
        if state == "available":
            break
        if state in {"failed", "deleted"}:
            raise SystemExit(f"NAT Gateway entered state={state}. Check AWS console for details.")
        print(f"     NAT state={state} ... waiting 10s")
        time.sleep(10)

    return nat_id, eip_alloc


def create_private_route_table(vpc_id: str, private_subnet_id: str, nat_gateway_id: str, project: str) -> str:
    rt_id = ec2.create_route_table(
        VpcId=vpc_id,
        TagSpecifications=[{
            "ResourceType": "route-table",
            "Tags": [{"Key": "Project", "Value": project}, {"Key": "Name", "Value": f"{project}-private-rt"}],
        }],
    )["RouteTable"]["RouteTableId"]

    # 0.0.0.0/0 -> NAT Gateway
    ec2.create_route(RouteTableId=rt_id, DestinationCidrBlock="0.0.0.0/0", NatGatewayId=nat_gateway_id)

    # Associate private RT to private subnet
    ec2.associate_route_table(RouteTableId=rt_id, SubnetId=private_subnet_id)
    return rt_id


# --------------------------
# AMI + SG + Instances
# --------------------------

def get_ubuntu_ami() -> str:
    """Ubuntu 22.04 LTS amd64 AMI from SSM public parameter (stable)."""
    param = ssm.get_parameter(
        Name="/aws/service/canonical/ubuntu/server/22.04/stable/current/amd64/hvm/ebs-gp2/ami-id"
    )
    return param["Parameter"]["Value"]


def tags(project: str, role: str) -> list[dict]:
    return [{"Key": "Project", "Value": project}, {"Key": "Role", "Value": role}]


def create_security_groups(vpc_id: str, project: str, ssh_cidr: str, gatekeeper_port: int, proxy_port: int) -> dict:
    ts = str(int(time.time()))

    sg_gatekeeper = ec2.create_security_group(
        VpcId=vpc_id,
        GroupName=f"{project}-gatekeeper-{ts}",
        Description=f"{project} Gatekeeper SG",
        TagSpecifications=[{"ResourceType": "security-group", "Tags": [{"Key": "Project", "Value": project}]}],
    )["GroupId"]

    sg_proxy = ec2.create_security_group(
        VpcId=vpc_id,
        GroupName=f"{project}-proxy-{ts}",
        Description=f"{project} Proxy SG",
        TagSpecifications=[{"ResourceType": "security-group", "Tags": [{"Key": "Project", "Value": project}]}],
    )["GroupId"]

    sg_mysql = ec2.create_security_group(
        VpcId=vpc_id,
        GroupName=f"{project}-mysql-{ts}",
        Description=f"{project} MySQL SG",
        TagSpecifications=[{"ResourceType": "security-group", "Tags": [{"Key": "Project", "Value": project}]}],
    )["GroupId"]

    # Gatekeeper inbound: public HTTP + SSH
    ec2.authorize_security_group_ingress(
        GroupId=sg_gatekeeper,
        IpPermissions=[
            {
                "IpProtocol": "tcp",
                "FromPort": gatekeeper_port,
                "ToPort": gatekeeper_port,
                "IpRanges": [{"CidrIp": "0.0.0.0/0", "Description": "Public Gatekeeper"}],
            },
            {
                "IpProtocol": "tcp",
                "FromPort": 22,
                "ToPort": 22,
                "IpRanges": [{"CidrIp": ssh_cidr, "Description": "SSH restricted"}],
            },
        ],
    )

    # Proxy inbound: only from Gatekeeper SG on proxy_port, plus SSH (debug)
    ec2.authorize_security_group_ingress(
        GroupId=sg_proxy,
        IpPermissions=[
            {
                "IpProtocol": "tcp",
                "FromPort": proxy_port,
                "ToPort": proxy_port,
                "UserIdGroupPairs": [{"GroupId": sg_gatekeeper, "Description": "Gatekeeper to Proxy"}],
            },
            {
                "IpProtocol": "tcp",
                "FromPort": 22,
                "ToPort": 22,
                "IpRanges": [{"CidrIp": ssh_cidr, "Description": "SSH restricted"}],
            },
        ],
    )

    # MySQL inbound: 3306 only from Proxy SG; 3306 from itself for replication; SSH (debug)
    ec2.authorize_security_group_ingress(
        GroupId=sg_mysql,
        IpPermissions=[
            {
                "IpProtocol": "tcp",
                "FromPort": 3306,
                "ToPort": 3306,
                "UserIdGroupPairs": [{"GroupId": sg_proxy, "Description": "Proxy to MySQL"}],
            },
            {
                "IpProtocol": "tcp",
                "FromPort": 3306,
                "ToPort": 3306,
                "UserIdGroupPairs": [{"GroupId": sg_mysql, "Description": "MySQL replication"}],
            },
            {
                "IpProtocol": "tcp",
                "FromPort": 22,
                "ToPort": 22,
                "IpRanges": [{"CidrIp": ssh_cidr, "Description": "SSH restricted"}],
            },
        ],
    )

    return {"sg_gatekeeper": sg_gatekeeper, "sg_proxy": sg_proxy, "sg_mysql": sg_mysql}


def run_instance(
    *,
    ami: str,
    instance_type: str,
    key_name: str,
    subnet_id: str,
    sg_id: str,
    project: str,
    role: str,
    associate_public_ip: bool,
) -> str:
    resp = ec2.run_instances(
        ImageId=ami,
        InstanceType=instance_type,
        MinCount=1,
        MaxCount=1,
        KeyName=key_name,
        TagSpecifications=[{"ResourceType": "instance", "Tags": tags(project, role)}],
        NetworkInterfaces=[{
            "DeviceIndex": 0,
            "SubnetId": subnet_id,
            "AssociatePublicIpAddress": associate_public_ip,
            "Groups": [sg_id],
        }],
    )
    return resp["Instances"][0]["InstanceId"]


def describe_instances(instance_ids: list[str]) -> dict:
    reservations = ec2.describe_instances(InstanceIds=instance_ids)["Reservations"]
    out: dict[str, dict] = {}
    for r in reservations:
        for it in r["Instances"]:
            iid = it["InstanceId"]
            tmap = {t["Key"]: t["Value"] for t in it.get("Tags", [])}
            out[iid] = {
                "instance_id": iid,
                "role": tmap.get("Role"),
                "state": it["State"]["Name"],
                "private_ip": it.get("PrivateIpAddress"),
                "public_ip": it.get("PublicIpAddress"),
            }
    return out


# --------------------------
# Main
# --------------------------

def main() -> None:
    key_name = os.environ.get("KEY_NAME")
    if not key_name:
        raise SystemExit("Please export KEY_NAME to an existing EC2 key pair name.")

    project = os.environ.get("PROJECT_TAG", "final_assignment")
    ssh_cidr = os.environ.get("SSH_CIDR", "0.0.0.0/0")
    gatekeeper_port = int(os.environ.get("GATEKEEPER_PORT", "8080"))
    proxy_port = int(os.environ.get("PROXY_PORT", "9000"))

    print("[1/8] Default VPC...")
    vpc_id = get_default_vpc_id()
    print(f"     VPC={vpc_id} CIDR={get_vpc_cidr(vpc_id)}")

    print("[2/8] Choose public subnet (reuse one default subnet) + ensure IGW route...")
    public_subnet_id = get_one_default_subnet_id(vpc_id)
    public_az = get_subnet_az(public_subnet_id)
    public_rt_id = ensure_public_route(public_subnet_id, vpc_id, project)
    print(f"     PublicSubnet={public_subnet_id} AZ={public_az} PublicRT={public_rt_id}")

    print("[3/8] Create private subnet (no public IP mapping)...")
    private_subnet_id = create_private_subnet(vpc_id, public_az, project)
    print(f"     PrivateSubnet={private_subnet_id} (AZ={public_az})")

    print("[4/8] Create NAT Gateway in public subnet (gives private subnet outbound internet)...")
    nat_id, eip_alloc_id = create_nat_gateway(public_subnet_id, project)
    print(f"     NAT={nat_id} EIP_Allocation={eip_alloc_id}")

    print("[5/8] Create private route table (0.0.0.0/0 -> NAT) and associate to private subnet...")
    private_rt_id = create_private_route_table(vpc_id, private_subnet_id, nat_id, project)
    print(f"     PrivateRT={private_rt_id}")

    print("[6/8] Security groups...")
    sgs = create_security_groups(vpc_id, project, ssh_cidr, gatekeeper_port, proxy_port)
    print(f"     SGs={sgs}")

    print("[7/8] Ubuntu AMI (22.04) from SSM...")
    ami = get_ubuntu_ami()
    print(f"     AMI={ami}")

    print("[8/8] Launch instances (Gatekeeper public, others private)...")
    gatekeeper_id = run_instance(
        ami=ami,
        instance_type="t2.large",
        key_name=key_name,
        subnet_id=public_subnet_id,
        sg_id=sgs["sg_gatekeeper"],
        project=project,
        role="gatekeeper",
        associate_public_ip=True,
    )
    proxy_id = run_instance(
        ami=ami,
        instance_type="t2.large",
        key_name=key_name,
        subnet_id=private_subnet_id,
        sg_id=sgs["sg_proxy"],
        project=project,
        role="proxy",
        associate_public_ip=False,
    )
    manager_id = run_instance(
        ami=ami,
        instance_type="t2.micro",
        key_name=key_name,
        subnet_id=private_subnet_id,
        sg_id=sgs["sg_mysql"],
        project=project,
        role="mysql-manager",
        associate_public_ip=False,
    )
    worker1_id = run_instance(
        ami=ami,
        instance_type="t2.micro",
        key_name=key_name,
        subnet_id=private_subnet_id,
        sg_id=sgs["sg_mysql"],
        project=project,
        role="mysql-worker-1",
        associate_public_ip=False,
    )
    worker2_id = run_instance(
        ami=ami,
        instance_type="t2.micro",
        key_name=key_name,
        subnet_id=private_subnet_id,
        sg_id=sgs["sg_mysql"],
        project=project,
        role="mysql-worker-2",
        associate_public_ip=False,
    )

    ids = [gatekeeper_id, proxy_id, manager_id, worker1_id, worker2_id]
    print(f"     Instance IDs: {ids}")

    # If any instance dies instantly (e.g., quota / bad params), waiter can fail.
    # Keeping it simple: let it error and you can check AWS console.
    ec2.get_waiter("instance_running").wait(InstanceIds=ids)

    info = describe_instances(ids)

    inventory = {
        "project": project,
        "region": os.environ.get("AWS_DEFAULT_REGION") or os.environ.get("AWS_REGION"),
        "network": {
            "vpc_id": vpc_id,
            "public_subnet_id": public_subnet_id,
            "private_subnet_id": private_subnet_id,
            "public_route_table_id": public_rt_id,
            "private_route_table_id": private_rt_id,
            "nat_gateway_id": nat_id,
            "nat_eip_allocation_id": eip_alloc_id,
        },
        "ports": {"gatekeeper": gatekeeper_port, "proxy": proxy_port, "mysql": 3306},
        "security_groups": {"gatekeeper": sgs["sg_gatekeeper"], "proxy": sgs["sg_proxy"], "mysql": sgs["sg_mysql"]},
        "nodes": {
            "gatekeeper": {
                "id": gatekeeper_id,
                "public_ip": info[gatekeeper_id]["public_ip"],
                "private_ip": info[gatekeeper_id]["private_ip"],
            },
            "proxy": {"id": proxy_id, "private_ip": info[proxy_id]["private_ip"]},
            "mysql_manager": {"id": manager_id, "private_ip": info[manager_id]["private_ip"]},
            "mysql_workers": [
                {"id": worker1_id, "private_ip": info[worker1_id]["private_ip"]},
                {"id": worker2_id, "private_ip": info[worker2_id]["private_ip"]},
            ],
        },
    }

    Path("scripts").mkdir(parents=True, exist_ok=True)
    Path("scripts/inventory.json").write_text(json.dumps(inventory, indent=2), encoding="utf-8")

    gk_ip = inventory["nodes"]["gatekeeper"]["public_ip"] or ""
    Path("scripts/gatekeeper_ip.txt").write_text(gk_ip, encoding="utf-8")

    print("✅ Wrote scripts/inventory.json")
    print(f"✅ Gatekeeper public IP: {gk_ip}")
    print("✅ Private nodes have outbound internet via NAT.")


if __name__ == "__main__":
    main()
