# An OpenLDAP with people that do not exist, only for make test-ldap and for the tests of kauth.
FROM alpine:3.22
RUN apk add --no-cache openldap openldap-back-mdb openldap-clients && mkdir -p /run/openldap /data
COPY slapd.conf people.ldif /etc/test/
RUN slapadd -f /etc/test/slapd.conf -l /etc/test/people.ldif && chown -R ldap:ldap /data
# The certificate comes in /tls, made by the test.
CMD ["slapd", "-d", "0", "-u", "ldap", "-g", "ldap", "-f", "/etc/test/slapd.conf", "-h", "ldap:/// ldaps:///"]
