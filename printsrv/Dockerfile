# GhostPCL (gpcl6): lê o PCL/PCL XL dos drivers originais para a Auditoria (filas -driver).
# A Artifex não publica binário Linux desde a 10.0.0: compilado do código-fonte oficial, com hash conferido.
FROM ubuntu:24.04@sha256:541f4bc68ba6724c7bbf055e3f8e9fd1be134f690a5521a22e7904249ed82f09 AS gpcl6
ARG GHOSTPDL_VERSAO=10.08.1
ARG GHOSTPDL_TAG=gs10081
ARG GHOSTPDL_SHA256=f90074d56cd9dd7577b3b9e23116f238b8fcc33b4fb8f6b077e8d135052e716c
RUN apt-get update && \
    apt-get install -y --no-install-recommends build-essential ca-certificates curl && \
    curl -fsSL -o /tmp/ghostpdl.tar.gz \
        "https://github.com/ArtifexSoftware/ghostpdl-downloads/releases/download/${GHOSTPDL_TAG}/ghostpdl-${GHOSTPDL_VERSAO}.tar.gz" && \
    echo "${GHOSTPDL_SHA256}  /tmp/ghostpdl.tar.gz" | sha256sum -c - && \
    tar xzf /tmp/ghostpdl.tar.gz -C /tmp && \
    cd "/tmp/ghostpdl-${GHOSTPDL_VERSAO}" && \
    ./configure --without-x --disable-cups --disable-gtk --without-tesseract --without-libpaper --without-pdftoraster && \
    make -j"$(nproc)" gpcl6 && \
    install -m 0755 bin/gpcl6 /usr/local/bin/gpcl6

FROM ubuntu:24.04@sha256:541f4bc68ba6724c7bbf055e3f8e9fd1be134f690a5521a22e7904249ed82f09
ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && \
    apt-get install -y --no-install-recommends \
        cups cups-client cups-bsd \
        samba samba-common-bin smbclient \
        winbind libpam-winbind libnss-winbind krb5-user \
        snmp \
        cups-filters ghostscript poppler-utils python3-pil \
        supervisor && \
    sed -i 's/^Listen localhost:631/Listen 0.0.0.0:631/' /etc/cups/cupsd.conf && \
    sed -i 's/^Browsing.*/Browsing No/' /etc/cups/cupsd.conf && \
    echo 'PageLogFormat "%p|%u|%j|%T|%P|%C|%{job-originating-host-name}|%{job-name}"' >> /etc/cups/cupsd.conf && \
    mkdir -p /var/spool/samba && chmod 1777 /var/spool/samba && \
    rm -rf /var/lib/apt/lists/*

COPY smb.conf /etc/samba/smb.conf
COPY krb5.conf /etc/krb5.conf
COPY supervisord.conf /etc/supervisor/conf.d/printserver.conf
COPY pagelog_api.py filas_cups.py /opt/
COPY captura_*.py /opt/
COPY --from=gpcl6 /usr/local/bin/gpcl6 /usr/local/bin/gpcl6
COPY filas.sh filas.conf /opt/printsrv/
RUN chmod 0755 /opt/printsrv/filas.sh
COPY backend-captura.py /usr/lib/cups/backend/captura
RUN chown root:root /usr/lib/cups/backend/captura && chmod 0700 /usr/lib/cups/backend/captura && \
    mkdir -p /var/spool/captura
COPY backend-pagecount.py /usr/lib/cups/backend/pagecount
RUN chown root:root /usr/lib/cups/backend/pagecount && chmod 0700 /usr/lib/cups/backend/pagecount

EXPOSE 631 139 445 137/udp 138/udp 8631

CMD ["/usr/bin/supervisord", "-n", "-c", "/etc/supervisor/supervisord.conf"]
