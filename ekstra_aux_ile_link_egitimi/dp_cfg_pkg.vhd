-- -----------------------------------------------------------------------------
-- dp_cfg_pkg
-- DisplayPort TX ayarlari: IP register adresleri, DPCD adresleri ve link
-- egitiminden sonra yazilan MSA / link zamanlama tablosu.
--
-- KAYNAK: Microchip "DisplayPort Tx User Guide" DS50003523B (IP v2.2).
-- Kilavuzda ADI ve ADRESI acikca verilen register'lar [UG] ile isaretli.
-- [TAHMIN] ile isaretli olanlarin adresi/bit duzeni kilavuzda yok: Libero'da IP
-- uretildikten sonra component/Microchip/SolutionCore/dp_transmitter/<surum>/
-- Stimulus/tc_videostream.txt dosyasindaki APB yazmalariyla karsilastirip
-- duzeltin. Hepsi bu dosyada; baska yerde sabit adres yok.
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

package dp_cfg_pkg is
    -- IP register'lari (APB bayt adresi)
    constant R_VIDEO_STREAM_EN : natural := 16#0000#;  -- [UG] 1 = video akisi acik
    constant R_LANE_NUMBER     : natural := 16#0008#;  -- [UG] aktif hat sayisi (1/2/4)
    constant R_SCRAMBLER_EN    : natural := 16#0010#;  -- [UG]
    constant R_TRAINING_PAT    : natural := 16#0018#;  -- [UG] 0 = yok, 1 = TPS1, 2 = TPS2 ...
    constant R_AUX_CMD         : natural := 16#0100#;  -- [UG] [23:16] bayt sayisi, [8] uzunluk gecerli, [3:0] komut
    constant R_AUX_ADDR        : natural := 16#0104#;  -- [UG]
    constant R_AUX_LEN         : natural := 16#0108#;  -- [UG] bayt sayisi - 1
    constant R_AUX_TXDATA      : natural := 16#010C#;  -- [UG] her yazma bir bayt
    constant R_AUX_RXDATA      : natural := 16#0124#;  -- [UG] her okuma bir bayt
    constant R_AUX_RXLEN       : natural := 16#012C#;  -- [UG] cevap uzunlugu (ilk bayt cevap kodu)
    constant R_HPD_STATUS      : natural := 16#0150#;  -- [UG] bit0 = HPD
    constant R_INT_MASK        : natural := 16#0184#;  -- [UG]
    constant R_INT_STATUS      : natural := 16#0188#;  -- [UG] bit1 AUX cevabi, bit3 HPD-IRQ, bit4 tak, bit5 cikar
    constant INT_W1C           : boolean := true;      -- [TAHMIN] int_status okunduktan sonra ayni degeri yazarak silinir

    -- AUX komutlari (DP standardi)
    constant AUX_NATIVE_WR : std_logic_vector(3 downto 0) := x"8";
    constant AUX_NATIVE_RD : std_logic_vector(3 downto 0) := x"9";

    -- link
    constant LINK_BW_RBR : std_logic_vector(7 downto 0) := x"06";   -- 1.62 Gbps/hat, DPCLK 40.5 MHz
    constant LINK_BW_HBR : std_logic_vector(7 downto 0) := x"0A";   -- 2.70 Gbps/hat, DPCLK 67.5 MHz

    -- video zamanlamasi (piksel cinsinden), varsayilan CEA-861 1080p60
    type vtiming_t is record
        h_act, h_fp, h_sync, h_bp : natural;
        v_act, v_fp, v_sync, v_bp : natural;
        hs_neg, vs_neg : boolean;
        pclk_khz : natural;
    end record;
    constant T1080P60   : vtiming_t := (1920, 88, 44, 148, 1080, 4, 5, 36, false, false, 148500);
    -- VESA DMT 1280x1024@60: 108 MHz, toplam 1688 x 1066, iki senkron da pozitif
    constant T1280X1024P60 : vtiming_t := (1280, 48, 112, 248, 1024, 1, 3, 38, false, false, 108000);
    -- Tasarimda kullanilan ekran modu: hem video_out hem MSA buradan alinir
    constant DISPLAY_TIMING : vtiming_t := T1280X1024P60;

    constant NVID : natural := 32768;     -- asenkron modda Mvid = Nvid * f_piksel / f_link_sembol

    type reg_entry_t is record
        addr : natural;
        data : std_logic_vector(31 downto 0);
    end record;
    type reg_table_t is array (natural range <>) of reg_entry_t;

    -- egitimden ONCE yazilanlar (cerceve kontrolu vb.)
    function pre_train_table(enh_framing : boolean) return reg_table_t;
    -- egitimden SONRA, scrambler ve video acilmadan once yazilanlar (MSA + link zamanlama)
    function stream_table(t : vtiming_t; lanes : natural; link_bw : std_logic_vector(7 downto 0)) return reg_table_t;
    function dpclk_khz(link_bw : std_logic_vector(7 downto 0)) return natural;
end package;

package body dp_cfg_pkg is
    function u32(n : natural) return std_logic_vector is
    begin
        return std_logic_vector(to_unsigned(n, 32));
    end function;

    function dpclk_khz(link_bw : std_logic_vector(7 downto 0)) return natural is
    begin
        return to_integer(unsigned(link_bw)) * 27000 / 4;    -- 0x06 -> 40500, 0x0A -> 67500, 0x14 -> 135000
    end function;

    function pre_train_table(enh_framing : boolean) return reg_table_t is
        variable t : reg_table_t(0 to 0);
    begin
        -- [TAHMIN] cerceve (enhanced framing) kontrol register'i: adres kilavuzda yok.
        if enh_framing then t(0) := (16#0004#, u32(1)); else t(0) := (16#0004#, u32(0)); end if;
        return t;
    end function;

    function stream_table(t : vtiming_t; lanes : natural; link_bw : std_logic_vector(7 downto 0)) return reg_table_t is
        variable r : reg_table_t(0 to 15);
        constant htot : natural := t.h_act + t.h_fp + t.h_sync + t.h_bp;
        constant vtot : natural := t.v_act + t.v_fp + t.v_sync + t.v_bp;
        constant dk   : natural := dpclk_khz(link_bw);
        variable hsp, vsp : natural;
        variable line_dp, hbl_dp, vbl_dp, tu_words : natural;
        variable mvid : natural;
    begin
        if t.hs_neg then hsp := 1; else hsp := 0; end if;
        if t.vs_neg then vsp := 1; else vsp := 0; end if;
        -- satir suresi DPCLK cinsinden: htot / f_pix * f_dpclk
        line_dp := (htot * dk + t.pclk_khz / 2) / t.pclk_khz;
        hbl_dp  := ((htot - t.h_act) * dk + t.pclk_khz / 2) / t.pclk_khz;
        vbl_dp  := (vtot - t.v_act) * line_dp;
        -- TU (64 sembol) basina hat basina gecerli veri sembolu = 64 * (f_pix*3 bayt/hat) / f_link_sembol
        --   f_link_sembol = 4 * dpclk; 4 sembol = 1 kelime
        tu_words := (64 * t.pclk_khz * 3 / lanes + 4 * dk * 4 - 1) / (4 * dk * 4);
        mvid := natural(real(NVID) * real(t.pclk_khz) / real(4 * dk));
        -- MSA alanlari 0x00C0..0x00EC (12 register) [UG: aralik]; SIRA [TAHMIN]
        r(0)  := (16#00C0#, u32(htot));                         -- Htotal
        r(1)  := (16#00C4#, u32(vtot));                         -- Vtotal
        r(2)  := (16#00C8#, u32(t.h_sync + t.h_bp));            -- Hstart
        r(3)  := (16#00CC#, u32(t.v_sync + t.v_bp));            -- Vstart
        r(4)  := (16#00D0#, u32(hsp * 32768 + t.h_sync));       -- HSP | HSW
        r(5)  := (16#00D4#, u32(vsp * 32768 + t.v_sync));       -- VSP | VSW
        r(6)  := (16#00D8#, u32(t.h_act));                      -- Hwidth
        r(7)  := (16#00DC#, u32(t.v_act));                      -- Vheight
        r(8)  := (16#00E0#, x"00000020");                       -- MISC0: bit0=0 asenkron saat, RGB, VESA, 8 bpc (7:5=001)
        r(9)  := (16#00E4#, x"00000000");                       -- MISC1
        r(10) := (16#00E8#, u32(mvid));                         -- Mvid (asenkron modda ASYNC_MVID_I kullanilir)
        r(11) := (16#00EC#, u32(NVID));                         -- Nvid
        -- link zamanlama 0x00F0..0x00FC [UG: adlar ve adresler]; degerlerin anlami [TAHMIN]
        r(12) := (16#00F0#, u32(hbl_dp));                       -- hblank_dpclk
        r(13) := (16#00F4#, u32(vbl_dp));                       -- vblank_dpclk
        r(14) := (16#00F8#, u32(line_dp));                      -- line_dpclk
        r(15) := (16#00FC#, u32(tu_words));                     -- tu_fill_words
        return r;
    end function;
end package body;
