# Reset local firewalld rules to borealis-dx image defaults (creates backup in $HOME)
[group('System')]
firewall-rules-reset:
    #!/usr/bin/bash
    /usr/share/ublue-os/just/scripts/firewall-rules-reset.sh
