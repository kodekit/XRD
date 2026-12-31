# Test servers only: xrdp plus VNC servers on one throwaway box.
ARG BASE=debian:13
FROM $BASE
COPY . /setup
RUN sh /setup/setup.sh
CMD ["/start.sh"]
