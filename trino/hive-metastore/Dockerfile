FROM apache/hive:4.0.0

ADD https://repo.maven.apache.org/maven2/org/postgresql/postgresql/42.7.3/postgresql-42.7.3.jar /opt/hive/lib/postgres.jar

USER root

RUN chmod a+r /opt/hive/lib/postgres.jar \
    && mkdir -p /opt/hive/auxlib \
    && cp /opt/hive/lib/postgres.jar /opt/hive/auxlib/postgres.jar \
    && chmod a+r /opt/hive/auxlib/postgres.jar \
    && test -s /opt/hive/auxlib/postgres.jar

USER hive

ENV HIVE_AUX_JARS_PATH=/opt/hive/auxlib
