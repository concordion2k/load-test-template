# JMeter Docker Image for AWS Distributed Load Testing
# Optimized for running on AWS Fargate

FROM amazoncorretto:11

# Build arguments
ARG JMETER_VERSION=5.6.3
ARG JMETER_PLUGINS_MANAGER_VERSION=1.10
ARG CMDRUNNER_VERSION=2.3

# Environment variables
ENV JMETER_HOME=/opt/apache-jmeter-${JMETER_VERSION}
ENV JMETER_BIN=${JMETER_HOME}/bin
ENV PATH=${JMETER_BIN}:${PATH}
# JVM heap settings for 16GB container with up to 3500 threads
# Memory budget:
#   - Heap: 8GB max (reduced to prevent long GC pauses at test end)
#   - Thread stacks: 256KB × 3500 = 875MB
#   - Metaspace: 512MB
#   - Native/JNI/buffers: ~1GB
#   - OS overhead: ~500MB
#   - GC/JVM overhead: ~1GB
#   - Total: ~11.9GB, leaving ~4GB headroom
# GC logging added to diagnose pauses
ENV HEAP="-Xms4g -Xmx8g -Xss256k -XX:MaxMetaspaceSize=512m -XX:+UseG1GC -XX:MaxGCPauseMillis=100 -Xlog:gc*:file=/jmeter/logs/gc.log:time,uptime,level,tags:filecount=2,filesize=10m"

# Install dependencies
RUN yum install -y \
    curl \
    python3 \
    python3-pip \
    ca-certificates \
    tar \
    gzip \
    coreutils \
    && pip3 install --no-cache-dir awscli \
    && yum clean all

# Download and install JMeter
RUN curl -L https://archive.apache.org/dist/jmeter/binaries/apache-jmeter-${JMETER_VERSION}.tgz -o /tmp/jmeter.tgz \
    && tar -xzf /tmp/jmeter.tgz -C /opt \
    && rm /tmp/jmeter.tgz

# Install JMeter Plugins Manager and Command Runner
RUN curl -L https://repo1.maven.org/maven2/kg/apc/jmeter-plugins-manager/${JMETER_PLUGINS_MANAGER_VERSION}/jmeter-plugins-manager-${JMETER_PLUGINS_MANAGER_VERSION}.jar \
    -o ${JMETER_HOME}/lib/ext/jmeter-plugins-manager-${JMETER_PLUGINS_MANAGER_VERSION}.jar \
    && curl -L https://repo1.maven.org/maven2/kg/apc/cmdrunner/${CMDRUNNER_VERSION}/cmdrunner-${CMDRUNNER_VERSION}.jar \
    -o ${JMETER_HOME}/lib/cmdrunner-${CMDRUNNER_VERSION}.jar

# Install useful JMeter plugins
RUN java -cp ${JMETER_HOME}/lib/ext/jmeter-plugins-manager-${JMETER_PLUGINS_MANAGER_VERSION}.jar \
    org.jmeterplugins.repository.PluginManagerCMDInstaller \
    && ${JMETER_BIN}/PluginsManagerCMD.sh install \
    jpgc-json=2.7,\
    jpgc-casutg=2.10,\
    jpgc-tst=2.6,\
    jpgc-functions=2.2

# Create directories for test files and results
RUN mkdir -p /jmeter/tests /jmeter/results /jmeter/logs

# Copy entrypoint script
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

# Set working directory
WORKDIR /jmeter

# Default command
ENTRYPOINT ["/entrypoint.sh"]
