# Run by the uploader through "pros user-script": prints the names of the programs on the brain. Writes nothing to it.
# "pros v5 read-file" can't be used: in PROS 3.5.6 it stops with an error before it opens the port.
from pros.cli.common import resolve_v5_port
from pros.serial.devices.vex import V5Device
from pros.serial.ports import DirectPort


def look():
    port = resolve_v5_port(None, 'system')[0]
    if not port:
        return  # PROS has said why
    brain = V5Device(DirectPort(port))
    files = [brain.get_file_metadata_by_idx(i)['filename'] for i in range(brain.get_dir_count())]
    for slot in (1, 2, 3, 4, 8):
        name = 'slot_%d.ini' % slot
        if name in files:
            ini = brain.read_ini(name)
            if ini is None:
                raise RuntimeError('No response while reading ' + name)
            print('BRAIN-SLOT %d %s' % (slot, ini.get('program', 'name', raw=True, fallback='')), flush=True)
    print('BRAIN-READ', flush=True)


look()
