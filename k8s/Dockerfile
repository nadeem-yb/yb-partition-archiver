# Job image for running the archiver as a Kubernetes CronJob.
# Build from the repository root:
#   docker build -f k8s/Dockerfile -t <registry>/yb-partition-archiver:<tag> \
#                --build-arg YB_VERSION=<same version as your clusters> .
#
# The YugabyteDB image is used as the base only for its ysqlsh and ysql_dump,
# which must match the clusters' major version. Settings, the table list, the
# password file and CA certificates are mounted at run time (see archive-cronjob.yaml).
ARG YB_VERSION=2026.1.2.0-b137
FROM yugabytedb/yugabyte:${YB_VERSION}

USER root
# AWS CLI v2 for TARGET=s3 (credentials come from the pod's IAM role / IRSA)
RUN arch="$(uname -m)" \
 && curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-${arch}.zip" -o /tmp/awscliv2.zip \
 && unzip -q /tmp/awscliv2.zip -d /tmp \
 && /tmp/aws/install \
 && rm -rf /tmp/aws /tmp/awscliv2.zip \
 && aws --version

COPY archive_partitions.sh restore_partition.sh /opt/archiver/
COPY sql/ /opt/archiver/sql/
RUN chmod 0755 /opt/archiver/*.sh

ENV PSQL=/home/yugabyte/bin/ysqlsh \
    DUMP=/home/yugabyte/postgres/bin/ysql_dump \
    LOCK_FILE=/tmp/archive_partitions.lock

USER 10001
WORKDIR /opt/archiver
ENTRYPOINT ["/opt/archiver/archive_partitions.sh"]
CMD ["-e", "/etc/archiver/archive.env", "-f", "/etc/archiver/tables.list"]
