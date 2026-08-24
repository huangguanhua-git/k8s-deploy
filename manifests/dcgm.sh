#!/bin/bash

# 44-dcgm-diag-install - Install NVIDIA DCGM Diagnostic Tool

# Copyright (C) 2024 Canonical
#
# --- Start MAAS 1.0 script metadata ---
# name: 44-dcgm-diag-install
# title: dcgm-diag-install
# description: Run dcgm-diag installation
# script_type: commissioning
# timeout: 0
# packages: {apt: []}
# --- End MAAS 1.0 script metadata ---

set -euo pipefail

# Define download URLs
DCGM_URL="http://10.10.249.14:8080/test-tools/datacenter-gpu-manager-4-cuda13_4.4.2-1_amd64.deb"
DCGM_CORE_URL="http://10.10.249.14:8080/test-tools/datacenter-gpu-manager-4-core_4.4.2-1_amd64.deb"

# Install dependencies
install_dcgm() {
	    echo "==================== INFO: Installing DCGM ===================="
	        mkdir -p /tmp/dcgm
		    wget -q -O /tmp/dcgm/datacenter-gpu-manager-4-cuda13_4.4.2-1_amd64.deb $DCGM_URL
		        wget -q -O /tmp/dcgm/datacenter-gpu-manager-4-core_4.4.2-1_amd64.deb $DCGM_CORE_URL
			    sudo dpkg -i /tmp/dcgm/*.deb
			        sudo systemctl start nvidia-dcgm.service
				    
				    echo -e "\n==================== INFO: Check DCGM Service Status ===================="
				        sudo systemctl status nvidia-dcgm.service
				}

				install_dcgm

				echo -e "\n==================== DCGM installation completed. ===================="
