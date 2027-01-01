# Spark on YARN with an Iceberg lakehouse

Shell scripts that turn plain RHEL 9 machines into a Spark 3.5.6 cluster on
Hadoop YARN 3.3.4. Jobs read and write files in MinIO and save tables in Apache
Iceberg through the Lakekeeper catalog.

```
 client ── spark-submit ──> master (ResourceManager, history servers)
                              │
                 ┌────────────┴────────────┐
              worker 1                  worker 2   (NodeManagers run the job)
                 └────────────┬────────────┘
                              │
             MinIO (files)  +  Lakekeeper (Iceberg table catalog)
```

MinIO and Lakekeeper are not installed by this repo. They must already run.

## Set your own values first

Every address and password here is a dummy. Addresses starting with `192.0.2.`
are reserved for examples and lead nowhere.

| What | Where |
| --- | --- |
| Node addresses, master first | `provisioning/addresses.txt` |
| MinIO address, key and secret | `conf/hadoop/common/core-site.xml`, `conf/spark/master/spark-defaults.conf`, `conf/spark/worker/spark-defaults.conf` |
| Lakekeeper address and warehouse | both `spark-defaults.conf` files |
| Passwords of the `spark` and `airflow` accounts | last lines of `bin/user.sh` |
| Master address for clients | `--rm-ip` of `clients/spark/install.sh` |

The SSH key pair is not in the repo. Make your own:

```bash
mkdir -p provisioning/keys
ssh-keygen -t ed25519 -f provisioning/keys/spark-cluster -N ""
```

## Install

Needed: RHEL or CentOS 9 on each machine, `sudo`, and internet access.

```bash
deps/fetch.sh                              # download the Java libraries
sudo bin/install_cluster.sh master         # on the master
sudo bin/install_cluster.sh worker         # on each worker
sudo clients/spark/install.sh --rm-ip <master address>   # optional client
```

Check it:

```bash
yarn node -list
curl -s http://spark-master:8088/ws/v1/cluster/apps
```

Run the sample jobs:

```bash
spark-submit --master yarn --deploy-mode cluster test/ICtoCSV.py
spark-submit --master yarn --deploy-mode cluster test/CSVToIceberg.py
```

## What is where

| Folder | Content |
| --- | --- |
| `bin/` | Install, uninstall, and service accounts |
| `provisioning/` | Firewall, SSH setup and port check, with its own README |
| `conf/` | Hadoop and Spark settings |
| `systemd/` | Service files for YARN and the history servers |
| `clients/spark/` | Small install for a machine that only submits jobs |
| `deps/` | Maven lists of the Java libraries |
| `test/` | Sample PySpark jobs |
| `endpoint.txt` | All ports and web addresses of the cluster |

## Known limits

- This is a proof of concept from October 2025. It was not installed again when
  the repo was cleaned for publishing; only the script syntax was checked.
- Memory settings are for workers with 32 GB.
- There is no Kerberos. Use it only inside a private network.

## License

MIT
