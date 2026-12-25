# MIPI_TRAINING_LITE_C0 : her MIPI veri hatti icin bir tane (tuvale 2 ornek koy)
# Kaynak: Microchip PolarFire SoC Video Kit referans tasarimi (H264_MM/MIPI_TRAINING_LITE_C0.tcl).
create_and_configure_core -core_vlnv {Microchip:SolutionCore:MIPI_TRAINING_LITE:1.0.0} -component_name {MIPI_TRAINING_LITE_C0} -params {\
"AUTO_RE_TRAINING:1"   }
