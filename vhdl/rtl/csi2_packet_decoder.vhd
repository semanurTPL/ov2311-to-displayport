-- -----------------------------------------------------------------------------
-- csi2_packet_decoder (2 hat, 16 bit/saat)
-- Hat birlestiriciden gelen kelimelerden CSI-2 paketlerini cikarir.
--   BASLIK (2 kelime) -> ECC kontrol/duzelt
--   kisa paket : FS/FE (CFG_VC icin)
--   uzun paket : WC bayt payload (CFG_DT ve CFG_VC eslesirse disari verilir),
--                ardindan 2 bayt CRC kontrolu
-- Kisit: WC cift olmali (OV2311 RAW10 satiri = 2000). Tek WC'li paketler atlanir.
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity csi2_packet_decoder is
    generic (
        CFG_DT : std_logic_vector(5 downto 0) := "101011";   -- 0x2B RAW10
        CFG_VC : std_logic_vector(1 downto 0) := "00"
    );
    port (
        clk               : in  std_logic;
        rst               : in  std_logic;
        din               : in  std_logic_vector(15 downto 0);
        din_valid         : in  std_logic;
        pkt_end           : in  std_logic;
        frame_start       : out std_logic;
        frame_end         : out std_logic;
        frame_num         : out std_logic_vector(15 downto 0);
        line_start        : out std_logic;
        line_end          : out std_logic;
        pix_data          : out std_logic_vector(15 downto 0) := (others => '0');   -- (7 downto 0) = ilk bayt
        pix_valid         : out std_logic;
        cnt_ecc_corrected : out unsigned(15 downto 0);
        cnt_ecc_error     : out unsigned(15 downto 0);
        cnt_crc_error     : out unsigned(15 downto 0);
        cnt_odd_wc        : out unsigned(15 downto 0);
        last_wc           : out std_logic_vector(15 downto 0);
        last_di           : out std_logic_vector(7 downto 0)
    );
end entity;

architecture rtl of csi2_packet_decoder is
    -- CRC-16 (polinom 0x1021, yansitilmis 0x8408, baslangic 0xFFFF), LSB once
    function crc16_byte(c : std_logic_vector(15 downto 0); b : std_logic_vector(7 downto 0)) return std_logic_vector is
        variable t  : std_logic_vector(15 downto 0) := c;
        variable fb : std_logic;
    begin
        for i in 0 to 7 loop
            fb := b(i) xor t(0);
            t  := '0' & t(15 downto 1);
            if fb = '1' then t := t xor x"8408"; end if;
        end loop;
        return t;
    end function;
    type st_t is (S_H0, S_H1, S_PAY, S_CRC, S_DONE);
    signal st        : st_t := S_H0;
    signal di_r      : std_logic_vector(7 downto 0) := (others => '0');
    signal wclo_r    : std_logic_vector(7 downto 0) := (others => '0');
    signal remaining : unsigned(15 downto 0) := (others => '0');
    signal pass      : std_logic := '0';
    signal first     : std_logic := '0';
    signal crc       : std_logic_vector(15 downto 0) := (others => '1');
    signal hdr, hdr_fix : std_logic_vector(23 downto 0);
    signal ecc_corr, ecc_bad : std_logic;
    signal c_eccc, c_ecce, c_crc, c_odd : unsigned(15 downto 0) := (others => '0');
begin
    hdr <= din(7 downto 0) & wclo_r & di_r;
    u_ecc : entity work.csi2_ecc
        port map (data_in => hdr, ecc_in => din(15 downto 8), data_out => hdr_fix,
                  corrected => ecc_corr, uncorrectable => ecc_bad);

    cnt_ecc_corrected <= c_eccc;
    cnt_ecc_error     <= c_ecce;
    cnt_crc_error     <= c_crc;
    cnt_odd_wc        <= c_odd;

    process(clk)
        variable di : std_logic_vector(7 downto 0);
        variable wc : std_logic_vector(15 downto 0);
        variable dt : std_logic_vector(5 downto 0);
        variable vc : std_logic_vector(1 downto 0);
    begin
        if rising_edge(clk) then
            di := hdr_fix(7 downto 0);
            wc := hdr_fix(23 downto 8);
            dt := di(5 downto 0);
            vc := di(7 downto 6);
            frame_start <= '0'; frame_end <= '0';
            line_start  <= '0'; line_end  <= '0';
            pix_valid   <= '0';
            if rst = '1' then
                st <= S_H0;
                c_eccc <= (others => '0'); c_ecce <= (others => '0');
                c_crc  <= (others => '0'); c_odd  <= (others => '0');
                last_wc <= (others => '0'); last_di <= (others => '0'); frame_num <= (others => '0');
            elsif pkt_end = '1' then
                st <= S_H0;
            elsif din_valid = '1' then
                case st is
                    when S_H0 =>
                        di_r <= din(7 downto 0); wclo_r <= din(15 downto 8); st <= S_H1;
                    when S_H1 =>
                        if ecc_corr = '1' then c_eccc <= c_eccc + 1; end if;
                        if ecc_bad = '1' then
                            c_ecce <= c_ecce + 1;
                            st <= S_DONE;                       -- basliga guvenilmez: paketi at
                        else
                            last_wc <= wc; last_di <= di;
                            if unsigned(dt) <= 15 then          -- kisa paket
                                if vc = CFG_VC then
                                    if dt = "000000" then frame_start <= '1'; frame_num <= wc; end if;
                                    if dt = "000001" then frame_end <= '1'; end if;
                                end if;
                                st <= S_DONE;
                            elsif wc(0) = '1' then
                                c_odd <= c_odd + 1;
                                st <= S_DONE;
                            elsif unsigned(wc) = 0 then
                                crc <= x"FFFF"; st <= S_CRC;
                            else
                                remaining <= unsigned(wc);
                                if dt = CFG_DT and vc = CFG_VC then pass <= '1'; else pass <= '0'; end if;
                                first <= '1';
                                crc   <= x"FFFF";
                                st    <= S_PAY;
                            end if;
                        end if;
                    when S_PAY =>
                        crc       <= crc16_byte(crc16_byte(crc, din(7 downto 0)), din(15 downto 8));
                        remaining <= remaining - 2;
                        first     <= '0';
                        if pass = '1' then
                            pix_data   <= din;
                            pix_valid  <= '1';
                            line_start <= first;
                            if remaining = 2 then line_end <= '1'; end if;
                        end if;
                        if remaining = 2 then st <= S_CRC; end if;
                    when S_CRC =>
                        if din /= crc then c_crc <= c_crc + 1; end if;
                        st <= S_DONE;
                    when S_DONE =>
                        null;   -- EoT (pkt_end) bekle
                end case;
            end if;
        end if;
    end process;
end architecture;
