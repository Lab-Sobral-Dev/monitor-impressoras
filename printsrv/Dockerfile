FROM ubuntu:24.04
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
COPY pagelog_api.py /opt/pagelog_api.py
COPY captura_*.py /opt/
COPY filas.sh filas.conf /opt/printsrv/
RUN chmod 0755 /opt/printsrv/filas.sh
COPY backend-captura.py /usr/lib/cups/backend/captura
RUN chown root:root /usr/lib/cups/backend/captura && chmod 0700 /usr/lib/cups/backend/captura && \
    mkdir -p /var/spool/captura
COPY backend-pagecount.py /usr/lib/cups/backend/pagecount
RUN chown root:root /usr/lib/cups/backend/pagecount && chmod 0700 /usr/lib/cups/backend/pagecount

EXPOSE 631 139 445 137/udp 138/udp 8631

CMD ["/usr/bin/supervisord", "-n", "-c", "/etc/supervisor/supervisord.conf"]
