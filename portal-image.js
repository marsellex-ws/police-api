import {randomBytes} from 'node:crypto';
import sharp from 'sharp';

export async function uploadPortalImage({bodyJson,req,HttpError,storageUpload,folder,size}) {
  const {base64} = await bodyJson(req,2_850_000);
  if (typeof base64 !== 'string' || !/^[A-Za-z0-9+/]+={0,2}$/.test(base64))
    throw new HttpError(400,'Не удалось прочитать файл');
  const bytes = Buffer.from(base64,'base64');
  if (bytes.length > 2_097_152) throw new HttpError(413,'Изображение превышает 2 МБ после сжатия');
  let picture;
  try {
    const source = sharp(bytes,{limitInputPixels:16_000_000});
    const {format} = await source.metadata();
    if (!['jpeg','png','webp'].includes(format)) throw Error('Unsupported format');
    picture = await source.rotate().resize({...size,fit:'inside',withoutEnlargement:true})
      .webp({quality:82}).toBuffer();
  } catch {
    throw new HttpError(400,'Выберите исправный файл PNG, JPG или WebP');
  }
  try {
    return await storageUpload(folder+'/'+randomBytes(16).toString('hex')+'.webp',picture,'image/webp','pd-portal-pictures');
  } catch {
    throw new HttpError(502,'Хранилище не приняло картинку. Повторите загрузку.');
  }
}
