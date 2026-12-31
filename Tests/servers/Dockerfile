# Test servers only: xrdp plus VNC servers on one throwaway box.
ARG BASE=debian:13
FROM $BASE
ARG DESKTOP=
COPY . /setup
RUN DESKTOP="$DESKTOP" sh /setup/setup.sh
CMD ["/start.sh"]
