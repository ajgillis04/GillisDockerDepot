# pxe image: dnsmasq as a PXE proxy-DHCP + TFTP server only (no DNS, never hands out
# addresses). See compose/server3/pxe.yaml.
FROM alpine:3.22
RUN apk add --no-cache dnsmasq
ENTRYPOINT ["dnsmasq", "--keep-in-foreground", "--log-facility=-"]
