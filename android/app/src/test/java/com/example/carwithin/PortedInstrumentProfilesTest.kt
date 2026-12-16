package com.example.carwithin

import java.io.IOException
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.Base64
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class PortedInstrumentProfilesTest {
    @Test
    fun travel23UsesAlignedGeometryAndItsOwnEncoderField() {
        val request = ByteBuffer.allocate(12).order(ByteOrder.LITTLE_ENDIAN)
            .putShort(450).putShort(834).putInt(25).putInt(2).array()
        val reply = TailingConnection.travel23CaptureReply(request)
        val decoded = ByteBuffer.wrap(reply).order(ByteOrder.LITTLE_ENDIAN)
        assertEquals(8, reply.size)
        assertEquals(0, decoded.int)
        assertEquals(448, decoded.short.toInt())
        assertEquals(832, decoded.short.toInt())
    }

    @Test
    fun newEasyConnProfilesSelectTheirOwnNegotiation() {
        val haojue = requireNotNull(InstrumentModel.HAOJUE_UFR150_VVL.profile)
        val qianjiang = requireNotNull(InstrumentModel.QJ_SAI_600_RS.profile)
        assertTrue(haojue.ufr150Vvl())
        assertEquals("com.steelmate.hjcnmoto", haojue.pxcPackage("fallback"))
        assertTrue(qianjiang.qj600Rs())
        assertEquals(800 to 480, qianjiang.width() to qianjiang.height())
        assertTrue(InstrumentModel.KOVE_800X_TRAVEL_2023.profile?.travel23() == true)
    }

    @Test
    fun nwt150Pro2025UsesAnExplicitAPAndOnlyItsOwnAdditionalControlAck() {
        val model = InstrumentModel.WUYANG_NWT150_PRO_2025
        val profile = requireNotNull(model.profile)
        assertTrue(model.supportsAp)
        assertFalse(model.usesNamedAp)
        assertEquals("192.168.49.1", model.apGateway)
        assertEquals(1024 to 608, profile.width() to profile.height())
        assertTrue(profile.easyConn())
        assertTrue(TailingConnection.isNwtClientInfoAck(profile, 0x10040))
        assertFalse(TailingConnection.isNwtClientInfoAck(profile, 0x103b0))
        assertFalse(TailingConnection.isNwtClientInfoAck(requireNotNull(InstrumentModel.HONDA_NWG150.profile), 0x10040))
    }

    @Test
    fun nwf150UsesItsOwnHotspotAndAPCanvas() {
        val nwf150 = InstrumentModel.HONDA_NWF150
        val profile = requireNotNull(nwf150.profile)
        assertEquals(StreamProfile.Transport.NS150GX_TCP, profile.transport())
        assertEquals(600 to 726, profile.width() to profile.height())
        assertEquals("192.168.0.1", nwf150.apGateway)
        assertTrue(nwf150.supportsAp && nwf150.usesNamedAp)
        assertTrue(nwf150.matches("NWF150-12ABCD"))
        assertFalse(nwf150.matches("NWG150-12ABCD"))
        assertFalse(InstrumentModel.HONDA_NS150GX.matches("NWF150-12ABCD"))
    }

    @Test
    fun zontesCaptureRequiresTheCurrentIdentityAndReturnsAnEightByteReply() {
        val signed = byteArrayOf(1, 2, 3)
        val body = ByteBuffer.allocate(32).order(ByteOrder.LITTLE_ENDIAN)
            .putShort(800).putShort(384).putInt(30).putInt(5).array() +
            Base64.getEncoder().encode(signed) + byteArrayOf(0)
        val response = TailingConnection.zontes150DCaptureReply(body, signed)
        val decoded = ByteBuffer.wrap(response).order(ByteOrder.LITTLE_ENDIAN)
        assertEquals(8, response.size)
        assertEquals(2, decoded.int)
        assertEquals(800, decoded.short.toInt())
        assertEquals(384, decoded.short.toInt())
    }

    @Test(expected = IOException::class)
    fun zontesCaptureRejectsAnotherAttemptsIdentity() {
        val body = ByteArray(32) + Base64.getEncoder().encode(byteArrayOf(1, 2, 3))
        TailingConnection.zontes150DCaptureReply(body, byteArrayOf(1, 2, 4))
    }

    @Test
    fun zeehoAliasesKeepTheirOwnProfilesAndRejectNinebotName() {
        val ae6 = InstrumentModel.ZEEHO_AE6
        val qianjiang = InstrumentModel.QJ_SAISA_450
        val qianjiang550es = InstrumentModel.QJ_SAISA_550_ES

        assertTrue(requireNotNull(ae6.profile).acceptsMediaSize(2048, 968))
        assertEquals(StreamProfile.Transport.ZEEHO_SE_PLUS_TCP, qianjiang.profile?.transport())
        assertEquals(StreamProfile.Transport.ZEEHO_SE_PLUS_TCP, qianjiang550es.profile?.transport())
        assertEquals(1280, qianjiang550es.profile?.width())
        assertEquals(720, qianjiang550es.profile?.height())
        // 550ES 用独立 profile 标记区分档位；赛 450 与极核 SE+ 复用传输但不带该标记。
        assertTrue(qianjiang550es.profile?.qj550Es() == true)
        assertFalse(qianjiang.profile?.qj550Es() == true)
        assertFalse(StreamProfile.zeehoSePlus().qj550Es())
        assertFalse(ae6.profile?.qj550Es() == true)
        // 标记随配置序列化保留，旧的 9 字段配置解码后默认为 false。
        assertEquals(qianjiang550es.profile, StreamProfile.decode(requireNotNull(qianjiang550es.profile).encode()))
        assertFalse(StreamProfile.decode("800,480,25,2500000,0,0,0,80,10").qj550Es())
        assertFalse(ae6.matches("DIRECT-9c4hIpQe5"))
        assertFalse(qianjiang.matches("DIRECT-9c4hIpQe5"))
        // 赛 550ES 档识别 qj_moto_P2P_* 热点；赛 450 档仍只认 ZEEHO- 前缀，互不影响。
        assertTrue(qianjiang550es.matches("qj_moto_P2P_4410"))
        assertTrue(qianjiang550es.matches("QJ_MOTO_P2P_AB12"))
        assertFalse(qianjiang.matches("qj_moto_P2P_4410"))
        // 550ES 专用 HUName 校验：接受实测供应商代号与热点名本身，拒绝空/空白与无关字符串。
        assertTrue(DeviceCatalog.matchesQj550EsHuName("qj_moto_P2P_4410", "GZLH03-DC0D"))
        assertTrue(DeviceCatalog.matchesQj550EsHuName("qj_moto_P2P_4410", "qj_moto_P2P_4410"))
        assertFalse(DeviceCatalog.matchesQj550EsHuName("qj_moto_P2P_4410", "qj_moto_P2P_4411"))
        assertFalse(DeviceCatalog.matchesQj550EsHuName("DIRECT-9c4hIpQe5", "GZLH03-DC0D"))
        assertFalse(DeviceCatalog.matchesQj550EsHuName("qj_moto_P2P_4410", ""))
        assertFalse(DeviceCatalog.matchesQj550EsHuName("qj_moto_P2P_4410", "   "))
        assertFalse(DeviceCatalog.matchesQj550EsHuName("qj_moto_P2P_4410", "CFDL01-AB12"))
        // 极核原厂规则保持不变，且 qj_moto 热点不会误入极核校验。
        assertTrue(DeviceCatalog.matchesZeehoHuName("ZEEHO-abc123", "ZEEHO-abc123"))
        assertFalse(DeviceCatalog.matchesZeehoHuName("ZEEHO-abc123", "qj_moto_P2P_4410"))
        assertFalse(DeviceCatalog.matchesZeehoHuName("qj_moto_P2P_4410", "GZLH03-DC0D"))
    }

    @Test
    fun reusedTransportsCarryTheNewDashboardsNativeGeometry() {
        for ((model, size) in listOf(
            InstrumentModel.KOVE_450_RALLY to (1280 to 640),
            InstrumentModel.KOVE_800X to (600 to 1024),
            InstrumentModel.BENELLI_552X_2024 to (800 to 480),
        )) {
            val profile = requireNotNull(model.profile)
            assertEquals(size, profile.width() to profile.height())
        }
        assertTrue(InstrumentModel.KOVE_450_RALLY.usesThinkerRide)
        assertTrue(InstrumentModel.KOVE_800X.usesThinkerRide)
        assertEquals(StreamProfile.Transport.EASYCONN_TCP, InstrumentModel.BENELLI_552X_2024.profile?.transport())
    }
}
