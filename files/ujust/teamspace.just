# Manage Teamspace AWS profiles & SSH config — select action interactively
[group('BI helpers')]
teamspace-manage:
    #!/usr/bin/bash
    /usr/share/ublue-os/just/scripts/manage-teamspace-config.sh

# Connect to a Teamspace EC2 instance via SSH over SSM
[group('BI helpers')]
teamspace-connect:
    #!/usr/bin/bash
    /usr/share/ublue-os/just/scripts/teamspace-connect-ssh.sh

# Forward a port through a Teamspace EC2 instance via SSM
[group('BI helpers')]
teamspace-tunnel:
    #!/usr/bin/bash
    /usr/share/ublue-os/just/scripts/teamspace-tunnel.sh

# Jump through a Teamspace EC2 instance to a target host via SSH ProxyJump (testing)
[group('BI helpers')]
teamspace-forward *args:
    /usr/share/ublue-os/just/scripts/teamspace-forward.sh {{ args }}

# Start an sshuttle VPN tunnel through a Teamspace EC2 instance with split-DNS (testing)
[group('BI helpers')]
teamspace-sshuttle *args:
    /usr/share/ublue-os/just/scripts/teamspace-sshuttle.sh {{ args }}
