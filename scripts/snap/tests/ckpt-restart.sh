set -u
D=~/macos27/dmtcp-inst/bin; B=~/macos27/snapbin; P=7791
rm -rf ck; mkdir ck
$D/dmtcp_coordinator --daemon --exit-on-last -p $P >/dev/null 2>&1
sudo -E $B/timens-exec 0 0 $(id -u) $(id -g) -- setsid $D/dmtcp_launch -p $P --ckptdir $PWD/ck --no-gzip ./t > out1.txt 2>&1 &
sleep 4; $D/dmtcp_command -p $P -bc; $B/clk > clocks; tail -1 out1.txt; $D/dmtcp_command -p $P -k; sleep ${GAP:-20}
read sm sb < clocks; read hm hb < <($B/clk); echo "offs $((sm-hm)) $((sb-hb))"
$D/dmtcp_coordinator --daemon --exit-on-last -p $P >/dev/null 2>&1
sudo -E $B/timens-exec $((sm-hm)) $((sb-hb)) $(id -u) $(id -g) -- setsid $D/dmtcp_restart -p $P ck/ckpt_t_*.dmtcp > out2.txt 2>&1 &
sleep 8; tail -4 out2.txt; $D/dmtcp_command -p $P -k
