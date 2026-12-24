//! Public re-export of the Indium 3D pet engine (`src/gfx/pet.zig`) for
//! external tools such as `flakefetch`, which build as their own module
//! rooted outside `src/`. Zinc itself imports the implementation directly.
const impl = @import("src/gfx/pet.zig");

pub const Vec3 = impl.Vec3;
pub const Mat4 = impl.Mat4;
pub const Bone = impl.Bone;
pub const Vert = impl.Vert;
pub const Part = impl.Part;
pub const Material = impl.Material;
pub const Interp = impl.Interp;
pub const Key = impl.Key;
pub const Channel = impl.Channel;
pub const Track = impl.Track;
pub const Anim = impl.Anim;
pub const Model = impl.Model;
pub const Player = impl.Player;
pub const RenderOpts = impl.RenderOpts;
pub const BlobError = impl.BlobError;

pub const encodeBlob = impl.encodeBlob;
pub const decodeBlob = impl.decodeBlob;
pub const sampleChannel = impl.sampleChannel;
pub const evalWorld = impl.evalWorld;
pub const frameMatrices = impl.frameMatrices;
pub const renderSoftware = impl.renderSoftware;
pub const shadeTexel = impl.shadeTexel;
pub const eulerZYXdeg = impl.eulerZYXdeg;
pub const matIdentity = impl.matIdentity;
pub const matMul = impl.matMul;
pub const matTranslation = impl.matTranslation;
pub const matScale = impl.matScale;
pub const transformPoint = impl.transformPoint;
pub const transformDir = impl.transformDir;
